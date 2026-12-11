--!strict

-- SessionLocker: DataStore session locking & save data management.
--
-- https://github.com/EmeraldSlash/SessionLocker
--
-- Created by Rio Manson-Hay (@EmeraldSlash)
--
-- Version: 15 (2026-12-11)
--
-- MARK: Change Log:
--
-- Version 15: Complete API redesign and rewrite.

local SessionLocker = {}

local LogService = game:GetService("LogService")

-- @SLTODO Maybe we should allow yielding in most user defined functions, as
-- it's mostly an arbitrary requirement which I enforce merely to make the
-- library code simpler. (e.g. what if function yields longer than the session
-- is alive? how do we handle that? I guess we will need to spawn the threads
-- and query them immediate-mode, which SUUUUUCKS.)

-- @SLTODO Transaction handling. Other APIs seem to do it via immutable data
-- changes, I'm not sure what this looks like for practical user code though...
-- Idk what the best way is.

-- @SLTODO Handle errors with PP.CanSaveProducts().

-- @SLTODO Need to test everything.

-- MARK: API Summary:
--
-- All callback functions get executed immediately without task.spawn() or
-- task.defer() unless specified otherwise. Yielding is forbidden, but thrown
-- errors are generally caught.
--
-- .LockerNew (): Locker
-- |
-- |   user defined systemic config (optional)
-- | Locker.SessionExpiry           : number
-- | Locker.SessionMaintainPeriod   : number
-- | Locker.RequestRetryCooldownMin : number
-- | Locker.RequestRetryCooldownMax : number
-- | Locker.CanAcquireReadOnlyData  : boolean
-- |
-- |   user-defined per-locker config (required)
-- | Locker.DataStore         : DataStore
-- | Locker.Key               : string
-- | Locker.AssociatedUserIds : {number}?
-- | Locker.Context           : any user data
-- |
-- |   user defined callbacks
-- | Locker.ExportSaveDataCopy = ()  (required)
-- | Locker.ImportSaveData     = ()?
-- | Locker.TransformSaveData  = ()?
-- | Locker.WatchLifecycle     = ()? (recommended)
-- | Locker.ProcessCommand     = ()?
-- | Locker.MigrateOldToLocker = ()?
-- | Locker.UpdateAsync        = ()?
-- | Locker.LogUserError       = ()?
-- | Locker.LogDataStoreError  = ()?
-- |
-- |   exposed api
-- | Locker:Derive             (): Locker
-- | Locker:Init               ()
-- | Locker:Update             (TimeNow)
-- | Locker:MarkShouldAcquire  (Id?)
-- | Locker:MarkShouldRelease  (Id?)
-- | Locker:MarkShouldSteal    (Id?, ShouldSteal, SilenceWarning?)
-- | Locker:MarkShouldSaveNow  ()
-- | Locker:MarkDeleted        ()
-- | Locker:GetPendingCommands (): {Command}
-- | Locker:TryProcessCommand  (Command): boolean
-- | Locker:WhenSaved          (Callback, SaveGen?): OutcomeConnection
-- | Locker:YieldUntilSaved    (SaveGen?): boolean
-- | Locker.SaveGen          : number
-- | Locker.SaveGenAcquired  : number
-- | Locker.SaveGenCommitted : number
-- | Locker.IsMounted        : boolean
-- | Locker.State            : string (type LifecycleEvent)
-- | Locker.IsIdling         : boolean
-- | Locker.IsAcquiring      : boolean
-- | Locker.IsReadOnly       : boolean
-- | Locker.IsRejected       : boolean
-- | Locker.IsAvailable      : boolean
-- | Locker.IsDeleted        : boolean
--
-- .CommandSenderNew ()
-- |
-- |   user defined callbacks
-- | CommandSender.UpdateAsync       = ()?
-- | CommandSender.LogDataStoreError = ()?
-- |
-- |   exposed api
-- | CommandSender:Update           (TimeNow): boolean
-- | CommandSender:ServerShutdownOk (): boolean
-- | CommandSender:Send             (Commands): SendIds
-- | CommandSender:YieldUntilSent   (SendIds): boolean
-- | CommandSender:WhenSent         (SendIds, Callback): OutcomeConnection
--
-- .MigrationStewardNew ()
-- | MigrationSteward:AddMigratorFor  (Version, Migrator)
-- | MigrationSteward:AddRegressorFor (Version, Migrator)
-- | MigrationSteward:ValidateExist   (MigrateFinalVersion, RegressFinalVersion): boolean
-- | MigrationSteward:CanMigrate      (SaveData): boolean
-- | MigrationSteward:CanRegress      (SaveData): boolean
-- | MigrationSteward:TryMigrate      (SaveData): SaveData?
-- | MigrationSteward:TryRegress      (SaveData): SaveData?
--
-- .ProductProcessorNew ()
-- |
-- |    user defined callbacks
-- | ProductProcessor.Process         = ()  (required)
-- | ProductProcessor.CanSaveProducts = ()?
-- | ProductProcessor.LogUserError    = ()?
-- |
-- |   exposed api
-- | ProductProcessor:Update              (): boolean
-- | ProductProcessor:ServerShutdownOk    (): boolean
-- | ProductProcessor:Validate            (UserData,
-- |                                       ReceiptInfo,
-- |                                       UserData): boolean
-- | ProductProcessor:WhenProcessed       (UserData,
-- |                                       ReceiptInfo,
-- |                                       UserData,
-- |                                       Callback): OutcomeConnection
-- | ProductProcessor:YieldUntilProcessed (UserData,
-- |                                       ReceiptInfo,
-- |                                       UserData): boolean
--
-- OutcomeConnection (obtained from methods' return value)
-- |
-- |   obtained from Locker only ("SavedConnection")
-- | OutcomeConnection.Locker    : Locker
-- | OutcomeConnection.SaveGen   : number
-- |
-- |   obtained from CommandSender only ("SentConnection")
-- | OutcomeConnection.CommandSender
-- | OutcomeConnection.Job
-- | OutcomeConnection.SendId
-- |
-- |   obtained from ProductProcessor only ("ProcessedConnection")
-- | OutcomeConnection.Job
-- |
-- |   exposed api
-- | OutcomeConnection.Callback  : thread | function
-- | OutcomeConnection.Connected : boolean
-- | OutcomeConnection.Done      : boolean
-- | OutcomeConnection.Success   : boolean
-- | OutcomeConnection:Disconnect()
-- | OutcomeConnection:Destroy   ()

-- MARK: Best practices:
--
-- 1. This library is able to seamlessly mount/unmount save data many times in a
--    single play session. For example, if the session lock is lost, it will be
--    automatically reacquired. You don't have to make use of this - for
--    example, when the session lock is lost the first time you can just kick
--    the player. But, for a seamless player experience, you can design your
--    game systems and replication to be able to handle save data being replaced
--    many times in a session. (Use Locker.WatchLifecycle to consume "mounted"
--    and "unmounted" events.)
--
-- 2. One downside of session locking is that a dead server may be holding a
--    lock for a noticeable period of time, which can annoy or confuse players
--    if they leave and quickly rejoin a different server. This can be mitigated
--    by forcibly stealing a lock (use Locker:MarkShouldSteal()), or by allowing
--    the library to load a read-only view of another session's save data (this
--    is an opt-in feature, which you get by setting
--    Locker.CanAcquireReadOnlyData to true).
-- 
-- 3. Separate storage & maintenance of Lockers from Player instances, tracking
--    them by UserId instead. This means if a player leaves and rejoins the game
--    before their session lock has been fully released, the same Locker and
--    session lock can be reused for their new session. (Otherwise, the player
--    might need to wait for the SAME server's old lock to be released and for a
--    new lock to be acquired, which is stupid - it wastes DataStore requests
--    and player's time.)
--
-- 4. Players whose data is not loaded should be given default save data, so
--    that game systems can work normally without special cases, and players can
--    play the game without waiting for data to load. If you specifically need
--    different behavior for players without loaded save data, check for that
--    intentionally. If you are willing to put in the effort, you can also merge
--    the offline/readonly data with the real loaded save data once it becomes
--    available. (Consume lifecycle "mounted" events, checking state like
--    Locker.IsAvailable and Locker.IsReadOnly.)
--
-- 5. When the session lock is not held yet, disable product purchases or other
--    important actions. (Check Locker.IsAvailable + consume "state_available"
--    and "state_released" lifecycle events, or use info from your data
--    mounting.)
--
-- 6. Wait for save data changes to be saved successfully before confirming a
--    product purchase or other important action. (Use
--    Locker:MarkShouldSaveNow(), Locker:WhenSaved()/Locker:YieldUntilSaved(),
--    or the ProductProcessor helper API.)
--
-- 7. Handle save data versioning by creating a deterministic version migration
--    pipeline. (You can run your migrator in the Locker.ImportSaveData
--    callback, and you can do quick data sanity checks in the
--    Locker.TransformSaveData callback. You can also use the MigrationSteward
--    helper API.) Downside: old servers won't be able to load data from servers
--    which saved newer versioned saved data. 
--
-- 8. To make changes to data without having a session lock, you can send
--    "commands", which will be atomically added to the session locking header.
--    (Use the CommandSender API or do it yourself.) Commands can then can be
--    processed by a server holding the session lock and applied to the real
--    save data, provided the Locker.ProcessCommand callback is defined.

--
-- Full Type Definitions
--

-- MARK: T Locker

export type Locker<T> = {
	--
	-- (Internal fields)
	--
	InUse: {[any]: boolean};
	InUseStealing: {[any]: boolean};
	SavedConnections: {SavedConnection<T>};
	AcquisitionNextAttemptAt: number;
	AcquisitionAttemptCount: number;
	Acquisition: LockerAcquisition?;
	Session: LockerSession?;

	--
	-- MARK: > OPTIONAL CONFIG
	--
	SessionExpiry: number; -- Default: 5*60 (5 minutes)
	SessionMaintainPeriod: number; -- Default: 2.5*60 (2.5 minutes)
	RequestRetryCooldownMin: number; -- Default: 1 second
	RequestRetryCooldownMax: number; -- Default: 10 seconds
	CanAcquireReadOnlyData: boolean; -- Default: false

	--
	-- MARK: > REQUIRED CONFIG
	--
	DataStore: DataStore;
	Key: string;
	-- ^ Key of the data in the DataStore.
	AssociatedUserIds: {number}?;
	-- ^ Stored in the DataStore for automating GDPR compliance.
	Context: T;
	-- ^ Optional but recommended. User data table passed to all callbacks.

	--
	-- MARK: > USER CALLBACKS
	--

	ExportSaveDataCopy: (Locker: Locker<T>, Context: T)->(any);
	-- ^ You need this function. This function must not yield.
	--
	-- This function will be called before each attempt to write the save data to
	-- DataStore (so if there are DataStore request failures, this function will
	-- be called multiple times). It should return an immutable deep copy of the
	-- canonical save data to be saved to the DataStore, so that it is a fixed
	-- representation of the save data at the point in time the function is
	-- called.
	--
	-- To improve performance for repeated failed DataStore attempts, you may
	-- cache the copy of save data to export. (Provided the save data table is
	-- recursively immutable.) However, you will need to implement a signalling
	-- mechanism to detect changes. At it's simplest, you could use a dirty
	-- flag which you then check when exporting. Here is an example:
	--
	--[[
	Context.SaveDataDirty = true -- Initial value to trigger first update.
	Locker.ExportSaveDataCopy = function(Locker, Context)
		if Context.SaveDataDirty then
			Context.SaveDataDirty = false
			Context.CachedSaveDataCopy = TableDeepCopy(Context.CanonicalSaveData)
		end
		return Context.CachedSaveDataCopy
	end
	-- Modify save data and signal that it is dirty.
	Context.CanonicalSaveData.Coins += 1
	Context.SaveDataDirty = true
	--]]

	ImportSaveData: ((Locker: Locker<T>, Context: T, SaveData: any, IsReadOnly: boolean)->(any))?;
	-- ^ You probably need this function. This function must not yield.
	--
	-- This function will be called after a session lock is successfully
	-- acquired. If it returns non-nil data (or if this function is not
	-- provided), the session will be considered valid and the returned data will
	-- be mounted. If it returns nil, the Locker will treat this session as a
	-- catastrophic failure and gracefully end the session and unmount data,
	-- entering "state_aquiring_rejected" in its lifecycle until the Locker is
	-- intentionally released via Locker:MarkShouldRelease(), in order to prevent
	-- request spam/looping from constantly cycling lock reacquire & import
	-- failure.
	--
	-- This function can be used to do save data version migration and
	-- validation, and it can also be used for operations intended only for
	-- "active" save data, such decompression or deserialization. You can also
	-- use it to merge offline save data with online save data, but be careful:
	-- you will need to make sure the previously stored save data is also offline
	-- save data.
	--
	-- It is safe to mutate the SaveData in place, or replace it with a new
	-- table, as the Locker does not store a reference to it.
	--
	-- Your code also needs to store a reference to the imported save data, as
	-- this system intentionally does not maintain a stable reference to it. You
	-- can use this function to store the reference (e.g. put it in the context
	-- table or somewhere else). However, you might prefer to use
	-- Locker.WatchLifecycle()'s "mounted" event for this purpose instead - it's
	-- up to your preferences, there is little difference.

	TransformSaveData: ((Locker: Locker<T>, Context: T, SaveData: any)->(any?))?;
	-- ^ You probably don't need this. This function must not yield. And it may
	-- be called multiple times for a single DataStore request so it should be
	-- deterministic and have no side effects.
	--
	-- This function will be called inside the DataStore:UpdateAsync() transform
	-- function. If it returns a non-nil value (or if this function is not
	-- provided), the locking will proceed, and the return value will be
	-- immediately saved. If it returns a nil value, the data will be considered
	-- invalid / unvailable (e.g. because you have an additional locking
	-- mechanism, or because the save data version is unknown to this server). 
	--
	-- This function can be used to do save data version migration and
	-- validation. But Locker.ImportSaveData() will be more appropriate for those
	-- tasks if they involve a lot of computational work. This function should
	-- not be used for tasks intended only for "active" save data, such as
	-- decompression or deserialization (unless you are doing those for
	-- validation purposes without changing the resulting data).
	--
	-- You can mutate SaveData in place, or you can return a new table. (If a new
	-- table is returned, the save data will be replaced with it.) In any case,
	-- the resulting save data will be immediately stored in the DataStore, as
	-- well as become available locally.

	WatchLifecycle: ((Locker: Locker<T>, Context: T, Event: LifecycleEvent, SaveData: any)->())?;
	-- ^ This function will be called at various points in the Locker's
	-- lifecycle. It is the only signalling mechanism this library provides. See
	-- definition of LifecycleEvent for more info.
	--
	-- The SaveData argument is only provided for the "mounted" event, which
	-- provides an alternative path for obtaining a save data table instead of
	-- using Locker.ImportSaveData().

	ProcessCommand: ((Locker: Locker<T>, Context: T, Command: Command)->(boolean))?;
	-- ^ This function is optional. This function allows you to process commands
	-- (messages from other servers that can be appended to save data even while
	-- the current server holds the lock).

	MigrateOldToLocker: ((Locker: Locker<T>, Context: T, OldSaveData: any, KeyInfo: DataStoreKeyInfo)->(any?))?;
	-- ^ This function is optional.
	--
	-- This function, if provided, allows you to migrate old save data (data not
	-- detected as valid session locker format) to this session locking library.
	-- Useful for a live game with an existing data store that needs to be
	-- migrated.
	--
	-- This function should return the new save data. You can mutate the old save
	-- data in place and return it, or you can make an entirely new table and
	-- return it, both cases will work. The old save data will come in like:
	--[[
	DataStore[Key] = OldSaveData
	--]]
	-- whereas the new save data will end up like:
	--[[
	DataStore[Key] = {
		Data = NewSaveData;
		... session locker fields ...;
	}
	--]]
	--
	-- If this function returns nil, the SessionLocker will cancel the DataStore
	-- request, refusing to take a lock.
	--
	-- !! If this function is not provided, SessionLocker will hard reject all
	-- save data which is not in the SessionLocker format!

	UpdateAsync: ((
		Locker: Locker<T>,
		Context: T,
		TransformFunction:
			(Data: any, KeyInfo: DataStoreKeyInfo)->(any?, {number}?),
		OsTimeDeadline: number
	)->())?;
	-- ^ This function is optional. This function is allowed to yield. 
	--
	-- If provided, it will be called instead of
	-- Locker.DataStore:UpdateAsync(Locker.Key, TransformFunction). Use it to
	-- manage to request budgets or track requests by e.g. putting updates into a
	-- queue. You can also use it to mock DataStores, modify real DataStore
	-- behavior (e.g. by making them readonly), or test with custom save data.

	LogUserError: ((
		Locker: Locker<T>,
		Context: T,
		Message: string,
		MessageContext: {[string]: any}?
	)->())?;
	-- ^ This function is an optional override for LogService:Warn() for errors
	-- in functions you provide. This function must never throw an error, as it
	-- will catastrophically break the code (unlike the other callbacks, for
	-- which errors are handled gracefully).

	LogDataStoreError: ((
		Locker: Locker<T>,
		Context: T,
		Message: string,
		MessageContext: {[string]: any}?, 
		AttemptCount: number
	)->())?;
	-- ^ This function is an optional override for LogService:Warn() for
	-- DataStore request errors. This function must never throw an error, as it
	-- will catastrophically break the code (unlike the other callbacks, for
	-- which errors are handled gracefully). This also gets an attempt count
	-- (attempt count = 1 for the first failed request, then gets incremented for
	-- every consecutive failed request). The attempt count resets when a request
	-- succeeds (or when requests are no longer desired), and it also corresponds
	-- to the exponential backoff time.

	--
	-- MARK: > EXPOSED API
	--

	Derive: (Template: Locker<T>)->(Locker<T>);
	-- ^ Use this to make a fresh locker derived / copied from a template locker.
	-- Only the user-defined table members (OPTIONAL CONFIG, REQUIRED CONFIG,
	-- USER CALLBACKS) will be copied, anything else must be copied manually.

	Init: (Locker: Locker<T>)->();
	-- ^ Use this to verify that the locker is set up correctly. Will check
	-- configuration.

	Update: (Locker: Locker<T>, TimeNow: number)->(boolean);
	-- ^ Update the locker (must call in an immediate-mode fashion, recommended
	-- to call on heartbeat). If this function returns true, the locker is
	-- completely idle (no one wants to acquire a lock, and no lock is currently
	-- held), so it is safe to delete. If it's appropriate in your code, you can
	-- call Locker:MarkDeleted() and forget about the Locker on your end too.

	MarkShouldAcquire: (Locker: Locker<T>, Id: any?)->();
	MarkShouldRelease: (Locker: Locker<T>, Id: any?)->();
	-- ^ These two functions let you indicate that you wish to acquire or release
	-- the session. This system allows multiple different pieces of code
	-- (identified by the Id argument) to indicate they wish to keep the session
	-- alive without conflicting with each other. So they are combined with
	-- logical OR: session is maintained if there are any Ids holding a lock. If
	-- Id is not provided, this function will just use the default Id.
	
	MarkShouldSteal: (Locker: Locker<T>, Id: any?, ShouldSteal: boolean, SilenceWarning: boolean?)->();
	-- ^ Given an Id which has been passed to Locker:MarkShouldAcquire(), sets
	-- whether the session lock can be stolen from any other sessions that have
	-- it or not. This marker will be cleaned up automatically when
	-- Locker:MarkShouldRelease() is called for that Id. This will print a
	-- warning if given an Id that is not currently tracked by
	-- Locker:MarkShouldAcquire(), although you can silence the warning using the
	-- SilenceWarning argument if you don't care.

	MarkShouldSaveNow: (Locker: Locker<T>)->();
	-- ^ Indicate that the save data should be written to DataStore
	-- immediately/ASAP, instead of waiting for the session maintenance autosave.
	-- Useful when you need to save something important, like a product purchase,
	-- or an item trading transaction. (When releasing the session, DataStore
	-- writes happen immediately, so you don't need to call this fynction to
	-- speed it up.)

	MarkDeleted: (Locker: Locker<T>)->();
	-- ^ Call this to indicate that the locker is no longer in use. This is
	-- recommended, but optional. Will enter the "state_deleted" state, and print
	-- warnings if deletion would be invalid.

	GetPendingCommands: (Locker: Locker<T>)->({Command});
	-- ^ Allows you to obtain a list (a copy) of all pending commands, if the
	-- Locker has an active session. Commands are processed automatically the
	-- first time they are seen in a session, but if that first time processing
	-- attempt fails, the command will show up in this list and will need to be
	-- processed manually if you want to complete the command in the same
	-- session.
	TryProcessCommand: (Locker: Locker<T>, Command: Command)->(boolean);
	-- ^ Allows you to indicate that you want a particular command to be
	-- processed. This will happen immediately. It will return true if the
	-- command was processed successfully (the process function returned true for
	-- this command). It will return false if processing failed (the process
	-- function returned false) or if the command does not exist or has already
	-- been processed.

	WhenSaved: (
		Locker: Locker<T>,
		Callback: (
			thread |
			(Saved: boolean, Connection: SavedConnection<T>)->()
		)?,
		SaveGen: number?
	)->(SavedConnection<T>);
	-- ^ Execute the callback when a specific generation of save data has been
	-- confirmed written to DataStore (if SaveGen argument is not provided, this
	-- will be the current generation at the time the function was called).
	--
	-- The callback will always be executed using task.defer(), even if the
	-- particular generation has already been written to DataStore.
	--
	-- > If the callback's first argument ("Saved") is true, this means the
	--   generation of data was saved successfully. If it is false, the
	--   generation of data was not saved and has been lost, which will happen if
	--   the session lock gets released before the data could be saved. It may
	--   also be false if the provided generation is older than the generation of
	--   the currently acquired session (< Locker.SaveGenAcquired), or newer than
	--   the current generation (> Locker.SaveGen), and a warning will be logged.
	--
	-- > The callback's second argument will be the SavedConnection (just for
	--   convenience in case you need it).
	--
	-- This function returns a SavedConnection, so you can check whether the data
	-- was written successfully via reading Connection.Success, and whether the
	-- save attempt is done via Connection.Done. You can also check whether the
	-- connection is still active or not via Connection.Connected.
	--
	-- You don't have to provide a callback, you can just use the returned
	-- SavedConnection alone as your signalling mechanism if you like. The
	-- signalling will only be accurate while the SavedConnection is connected.
	-- The connection is automatically disconnected when the callback runs, so
	-- you don't need to disconnect it yourself unless you're really thrashing
	-- connections.

	YieldUntilSaved: (
		Locker: Locker<T>,
		SaveGen: number?
	)->(boolean);
	-- ^ Yield the running thread until a specific generation of save data has
	-- been confirmed written to DataStore (if SaveGen argument is not provided,
	-- this will be the current generation at the time the function was called).
	-- 
	-- Behaves the same as WhenSaved, with one exception: If this generation was
	-- already saved at the time of the call, this function will not yield at
	-- all. Otherwise, it will yield, and be resumed with task.defer().

	SaveGen           : number; -- The current generation of data.
	SaveGenAcquired   : number; -- The generation of data when the session was
	                            -- acquired, the earliest valid generation for
									    -- YieldUntilSaved and WhenSaved.
	SaveGenCommitted  : number; -- The generation of data that has been saved.
	-- ^ These three fields are monotonic integers that track the "generations"
	-- of save data, so that we can distinguish between what exact data has been
	-- written to DataStore, and what hasn't been written yet.
	--
	-- After the system calls the user-defined Locker:ExportSaveDataCopy() and
	-- gets valid save data back, Locker.SaveGen will be incremented so that
	-- changes made to the save data while the DataStore request is in progress
	-- (the new Locker.SaveGen) can be distinguished from changes made that are
	-- being written to DataStore (the previous Locker.SaveGen).
	--
	-- Acquiring a new session will also increment Locker.SaveGen, and set
	-- Locker.SaveGenAcquired which will prevent querying previous generations.
	-- This happens both for a real session and a readonly session.
	--
	-- Here is what generations look like in every situation:
	-- ... init ...
	-- SaveGen = 0
	-- SaveGenAcquired = 0
	-- SaveGenCommitted = 0
	-- ... ACQUIRE session ...        (SaveGen == 0)
	-- SaveGen = 1
	-- SaveGenAcquired = 1
	-- SaveGenCommitted = 0
	-- ... modify save data...        (SaveGen == 1)
	-- execute ExportSaveDataCopy()   (SaveGen == 1)
	-- SaveGen = 2
	-- ... perform save ...           (SaveGen < SaveGenCommitted)
	-- SaveGenCommitted = 1
	-- execute ExportSaveDataCopy()   (SaveGen == 2)
	-- SaveGen = 3
	-- ... save request fail ...      (SaveGen < SaveGenCommitted)
	-- execute ExportSaveDataCopy()   (SaveGen == 3)
	-- SaveGen = 4
	-- ... perform save & RELEASE ... (SaveGen < SaveGenCommitted)
	-- SaveGenCommitted = 3
	-- ... flush waiting threads ...
	-- ... ACQUIRE session again ...  (SaveGen == 4)
	-- SaveGen = 5
	-- SaveGenAcquired = 5
	-- SaveGenCommitted = 4
	-- ... modify save data...        (SaveGen == 5)
	-- execute ExportSaveDataCopy()   (SaveGen == 5)
	-- SaveGen = 6
	-- ... save request fail ...      (SaveGen < SaveGenCommitted)
	-- ... session lock LOST ...      (SaveGen < SaveGenCommitted)
	-- ... flush waiting threads ...  (SaveGen < SaveGenCommitted)
	-- ... ACQUIRE session again ...  (SaveGen < SaveGenCommitted)
	-- SaveGen = 7
	-- SaveGenAcquired = 7
	-- SaveGenCommitted = 6

	IsMounted  : boolean; -- (orthogonal to Locker.State)
	State: LifecycleEvent;
	IsIdling   : boolean; -- state_idling
	IsAcquiring: boolean; -- state_acquiring | state_acquiring_readonly | state_acquiring_rejected
	IsReadOnly : boolean; -- state_acquiring_readonly
	IsRejected : boolean; -- state_acquiring_rejected
	IsAvailable: boolean; -- state_available 
	IsDeleted  : boolean; -- state_deleted
	-- ^ These fields can be used to query the state of the session locker, which
	-- may be important for deciding how to handle the data. See definition of
	-- LifecycleEvent for more info.
	--
	-- NOTE: IsReadOnly and IsRejected are both "acquiring" states, so
	-- IsAcquiring will be true if they are true. If you need a more precise
	-- conditional, check the State field directly.
}

-- MARK: T Lifecycle Event
-- Defines the various lifecycle states & the events they may trigger.
export type LifecycleEvent =

	| "state_idling"
	-- ^ The locker does not have a lock and is not attempting to acquire one.
	-- Transition to: state_acquiring, state_deleted.

	| "state_acquiring"
	-- ^ The locker is attempting to acquire a lock. Transition to: state_idling,
	-- state_acquiring_readonly, state_acquiring_rejected.

	| "state_acquiring_readonly"
	-- ^ The locker is attempting to acquire a lock. Although the locker has not
	-- taken a lock, it has managed to obtain the save data, and will attempt to
	-- import & mount it. So the data is read-only, and the Locker is still
	-- attempting to acquire the save data (triggers the *_acquire_attempt
	-- events). Transition to: state_acquiring_rejected, state_available,
	-- state_idling.
	--
	-- If successfully imported, will trigger "mounted" after state enter, and
	-- "unmounted" before state exit. If import failed, will trigger "unmounted"
	-- after state enter if something was previously mounted.

	| "state_acquiring_rejected"
	-- ^ The locker acquired the session lock, but the user-defined
	-- Locker.ImportSaveData function returned false. The acquired lock will be
	-- released ASAP, and the next acquire attempt will happen after a
	-- significant amount of time (to reduce datastore requests). Transition to:
	-- state_idling, state_acquiring.
	--
	-- Will trigger "unmounted" after state enter if something was previously
	-- mounted.

	| "state_available"
	-- ^ The locker holds the session lock and has valid data ready to use.
	-- Transition to: state_idling, state_acquiring.

		| "acquired"
		-- ^ Triggered after state enter. The locker now holds the session lock -
		-- data may or may not be valid.
		--
		-- If data was successfully imported, will then trigger "mounted".

		| "released"
		-- ^ Triggered before state exit. The locker's session lock has been
		-- released via any means.
		--
		-- If data was successfully imported when it was acquired earlier, will
		-- then trigger "unnmounted".

			| "released_graceful"
			-- ^ Session lock was released intentionally.
			| "released_lost"
			-- ^ Session lock was lock was lost, e.g. another server stole the
			-- lock.
		
	| "state_deleted"
	-- ^ The lock has been released, and the usage code has indicated it wants to
	-- destroy/clean up this Locker. It will never be used again. Transition to:
	-- nothing.

	| "mounted"
	-- ^ Triggered when new save data has been obtained and imported
	-- successfully. Data may be readonly (state_acquiring_readonly), or it may
	-- writable and correspond to an acquired session (state_available).
	--
	-- This function should also be understood to be unmounting or replacing any
	-- previously mounted data, so if a particular instantiation of your data
	-- requires any cleanup (that you would usually do in "unmounted") then you
	-- probably need to do that here as well for the previously mounted data.
	--
	-- Observing this event is not technically required, because it always
	-- happens after the user-defined Locker.ImportSaveData function succeeds. So
	-- you can just do things in there instead. But, if you prefer to keep your
	-- data lifetime management symmetrical or all in one place, then you will
	-- want to observe this event.
	--
	| "unmounted"
	-- ^ Triggered when the mounted save data is no longer relevant. This may
	-- happen when the session lock has been released (transitioning out of
	-- state_available into state_idling or state_acquiring), or when readonly
	-- data has been evicted (transitioning out of state_acquiring_readonly into
	-- state_acquiring or state_idling). This function is especially useful
	-- because it gives you one place to reset all your save data for every
	-- situation where that is necessary (including when the
	-- Locker.ImportSaveData function returns nil or throws an error).

-- MARK: T SavedConnection
export type SavedConnection<T> = {
	Locker: Locker<T>;
	SaveGen: number;
	-- ^ This is the generation of save data that this connection is watching out
	-- for.
	Callback: (thread | (Saved: boolean, Connection: SavedConnection<T>)->())?;
	-- ^ This is the callback or thread which the user optionally provided, it
	-- will be called/resumed via task.defer() when 1) this generation of save
	-- data is written to DataStore or 2) the session lock is released AKA the
	-- data is lost.

	Connected: boolean;
	Done: boolean;
	Success: boolean;
	-- ^ You can read these to see the state. (Generally, Connected == not Done,
	-- except if the Connection was disconnected early by the user.)

	Disconnect: (Connection: SavedConnection<T>)->();
	Destroy: (Connection: SavedConnection<T>)->();
	-- ^ These two methods are identical.
}

-- v Same as Locker, but specifies Context as any instead of requiring it to be
-- a specific value.
export type LockerAny = Locker<any>

-- MARK: T Command
--
-- Commands are changes that can be added a session locked DataStore without
-- taking a lock. Commands can be processed by a Locker while it has a session
-- lock, via the user-defined Locker.ProcessCommand callback.
--
-- You can send commands via the CommandSender API, or manually yourself - it's
-- a simple UpdateAsync() which appends commands to the array Header.Commands:
-- {Command}?.
--
export type Command = {
	-- Uniquely identifies this command. It's a randomly generated string which
	-- shouldn't collide with any other commands. (This ID is generated
	-- automatically by the CommandSender API.)
	_Id: string;

	-- You can put anything else into a command. For example, it is recommended
	-- you provide as unique string identifier for every command type that you
	-- can check, to provide command disambiguation & versioning.
	--[[
	Op: "give_coins_v1" | "give_coins_v2" | "give_item";
	--]]
}

-- MARK: T CommandSender
export type CommandSender = {
	--
	-- (Internal fields.)
	--
	SendIdAccumulator: number;
	Job_ByKey_ByDataStore: {[DataStore]: {[string]: CommandSendJob}};
	
	--
	-- MARK: > OPTIONAL CONFIG
	--
	RequestRetryCooldownMax: number; -- Default: 1 second
	RequestRetryCooldownMin: number; -- Default: 10 seconds
	CreateHeaderIfMissing: boolean; -- Default: false
	-- ^ If this is true, when attempting to send commands to a key which doesn't
	-- have any data stored in it, default empty SessionLocker data will be
	-- created. If it's false, sending commands to such a key will fail in the
	-- usual way.

	UpdateAsync: ((
		CS: CommandSender,
		Job: CommandSendJob,
		TransformFunction:
			(Header: Header?, KeyInfo: DataStoreKeyInfo)->(Header?, {number}?)
	)->())?;
	-- ^ This function is optional. This function is allowed to yield. 
	--
	-- If provided, it will be called instead of
	-- Job.DataStore:UpdateAsync(Job.Key, TransformFunction). Use it to manage to
	-- request budgets or track requests by e.g. putting updates into a queue.
	-- You can also use it to mock DataStores, modify real DataStore behavior
	-- (e.g. by making them readonly), or test with custom save data.

	--
	-- MARK: > USER CALLBACKS
	--
	LogDataStoreError: ((
		CS: CommandSender,
		Job: CommandSendJob,
		Message: string,
		MessageContext: {[string]: any}?
	)->())?;
	-- ^ This function is an optional override for LogService:Warn() for
	-- DataStore request errors. This function must never throw an error, as it
	-- will catastrophically break the code (unlike the other callbacks, for
	-- which errors are handled gracefully). You can also get the attempt count
	-- from Job.AttemptCount (attempt count = 1 for the first failed request,
	-- then gets incremented for every consecutive failed request). The attempt
	-- count resets when a request succeeds (or when requests are no longer
	-- desired), and it also corresponds to the exponential backoff time.

	--
	-- MARK: > EXPOSED API
	--
	Update: (CS: CommandSender, TimeNow: number)->boolean;
	-- ^ Update the command sender (must call in an immediate-mode fashion,
	-- recommended to call on heartbeat). If this function returns true, the
	-- command sender is idle: there are no commands waiting to be sent, so it's
	-- safe to delete the command sender.
	ServerShutdownOk: (CS: CommandSender)->boolean;
	-- ^ Check this in a loop on BindToClose() to prevent server from shutting
	-- down while still sending commands. The return value happens to be
	-- equivalent to CommandSender:Update()'s return value.
	
	QueueSend: (
		CS: CommandSender,
		DataStore: DataStore,
		Key: string,
		Commands: {Command}
	)->(number);
	-- ^ Write some commands to a particular DataStore key, without needing to
	-- acquire a session lock. The write will fail if the DataStore key's
	-- contents are in an invalid format (not recognized as a SessionLocker
	-- header). This function completes immediately: the return value of this
	-- function will be a unique ID identifying the sending of these particular
	-- commands, which you can give to CommandSender:YieldUntilSent() or
	-- CommandSender:WhenSent() to wait for the commands to be sent.

	WhenSent: (
		CS: CommandSender,
		SendId: number,
		Callback: (thread|(boolean, SentConnection)->())?
	)->(SentConnection);
	-- ^ Executes the callback when the group of commands identified by SendId
	-- have been written to DataStore (or when the write fails because the
	-- DataStore was in an invalid format).
	-- 
	-- Behaves very similarly to Locker:WhenSaved(), so see that for details.
	--
	YieldUntilSent: (CS: CommandSender, SendId: number)->(boolean);
	-- ^ Yields the running thread until the group of commands identified by SendId 
	-- have been written to DataStore (or when the write fails because the
	-- DataStore was in an invalid format).
	--
	-- Behaves very similarly to Locker:YieldUntilSaved(), so see that for
	-- details.
}
export type CommandSendJob = AsyncPcall & {
	DataStore: DataStore;
	Key: string;
	AttemptCount: number;
	NextAttemptAt: number;
	Commands: {Command};
	SendIds: {number};
	SentConnections: {SentConnection};
	TransformContext: CommandSendJobTransformContext?;
}
export type CommandSendJobTransformContext ={
	Outcome: string?;
	Commands: {Command}?;
	SendIds: {number}?;
}
-- NOTE: There is actually no path to failing a SentConnection right now. They
-- will always succeed, or yield forever.
export type SentConnection = {
	Job: CommandSendJob;
	SendId: number;
	-- ^ This is the ID of the group of commands to be sent that this connection
	-- is waiting for.
	Callback: (thread | (Sent: boolean, Connection: SentConnection)->())?;
	-- ^ This is the callback or thread which the user optionally provided, it
	-- will be called/resumed via task.defer() when 1) these commands are written
	-- to DataStore or 2) the send is cancelled (e.g. because data was invalid).

	Connected: boolean;
	Done: boolean;
	Success: boolean;

	Disconnect: (Connection: SentConnection)->();
	Destroy: (Connection: SentConnection)->();
	-- ^ These two methods are identical.
}

-- MARK: T MigrationSteward
export type MigrationSteward = {
	Migrators: {[number]: Migrator};
	-- ^ Migrators make the data go from an old version to a new version.
	-- Migrators tend to be densely filled out as the game needs to be able to
	-- handle any version of old save data.
	Regressors: {[number]: Migrator};
	-- ^ Regressors make the data go from a new version to an old version
	-- (sometimes this is desired for backwards compatibility reasons).
	-- Regressors tend to be sparsely filled out as regressions for backwards
	-- compatibility tend to be selective and temporary.

	AddMigratorFor: (MS: MigrationSteward, Version: number, Migrator: Migrator)->();
	AddRegressorFor: (MS: MigrationSteward, Version: number, Regressor: Migrator)->();
	-- ^ Register migrator and regressor functions for a particular version.

	ValidateExist: (MS: MigrationSteward, MigratorVersion: number?, RegressorVersion: number?)->(boolean);
	-- ^ Validates that regressors and migrators exist for a particular version.

	CanMigrate: (MS: MigrationSteward, SaveData: any)->(boolean);
	CanRegress: (MS: MigrationSteward, SaveData: any)->(boolean);
	-- ^ Returns true if a migrator exists for this save data, or false
	-- otherwise. Useful as a quick check when called by
	-- Locker.TransformSaveData().

	TryMigrate: (MS: MigrationSteward, SaveData: any, MigrationInfo: any?)->(any);
	-- ^ Can mutate the input data or return a new copy. Migrates the save data
	-- to the latest version defined by its migrators. Returns buk if final data
	-- version is not found in the migrator table, or migration fails, otherwise
	-- it returns the migrated save data.

	TryRegress: (MS: MigrationSteward, SaveData: any, MigrationInfo: any?)->(any);
	-- ^ Can mutuate the input data or return a new copy. Regresses the save data
	-- to the version defined by its regressors. Returns nil if final data
	-- version is not found in the migrator table, or regression fails, otherwise
	-- it returns the migrated save data.
}
-- A migrator returns nil if migrating this data version failed, otherwise it
-- returns the migrated data. It can mutate the input data and/or return a new
-- copy of it, either way is fine, as long the final data table is returned.
export type Migrator = (SaveData: any)->(any);

-- MARK: T ProductProcessor
export type ProductProcessor = {
	--
	-- (Internal fields)
	--
	Jobs: {ProductProcessorJob};

	--
	-- MARK: > USER CALLBACKS
	--
	
	Process: ((
		Op: ProductOp,
		UserData: any,
		ReceiptInfo: ReceiptInfo,
		Locker: LockerAny
	)->(ProductVerdict?, LockerAny?))?;
	-- ^ This callback is required. It will be executed for all product
	-- processing related events. So this callback should know about all your
	-- products and be able to process them. The callback will be given an "Op"
	-- which identifies what the particular invokation of the callback is for,
	-- see definition of the ProductOp type below for more information.
	
	CanSaveProducts: ((Locker: LockerAny)->(boolean))?;
	-- ^ This callback is optional. By default, the system will check
	-- Locker.IsAvailable to check if products can be processed & saved for a
	-- particular Locker (including the extra Locker returned by the Process
	-- function "apply" op). This function if provided will override that check,
	-- so you can use it to check other conditions, e.g. your game code's save
	-- data mounting. Because this is an override, you will need to check
	-- Locker.IsAvailable or an equivalent condition as well, don't forget!

	LogUserError: ((
		PP: ProductProcessor,
		Message: string,
		MessageContext: {[string]: any}?
	)->())?;
	-- ^ This function is an optional override for LogService:Warn() for errors
	-- in functions you provide. This function must never throw an error, as it
	-- will catastrophically break the code (unlike the other callbacks, for
	-- which errors are handled gracefully).

	--
	-- MARK: > EXPOSED API
	--

	Update: (PP: ProductProcessor, TimeNow: number)->boolean;
	-- ^ Update the product processor (must call in an immediate-mode fashion,
	-- recommended to call on heartbeat). If this function returns true, the
	-- product processor is idle: there are no products waiting or currently
	-- being processed, so it's safe to delete the product processor.
	ServerShutdownOk: (PP: ProductProcessor)->boolean;
	-- ^ Check this in a loop on BindToClose() to prevent server from shutting
	-- down while still processing products. The return value happens to be
	-- equivalent to ProductProcessor:Update()'s return value.

	Validate: (
		PP: ProductProcessor,
		UserData: any,
		ReceiptInfo: ReceiptInfo,
		Locker: LockerAny
	)->(boolean);
	-- ^ This is just a helper for calling ProductProcessor.Process("validate", ...)
	-- so that you can easily get a boolean true/false return value instead of
	-- having to handle the various possible ProductVerdict return values
	-- manually.

	WhenProcessed: (
		PP: ProductProcessor,
		UserData: any,
		ReceiptInfo: ReceiptInfo,
		Locker: LockerAny,
		Callback: (thread|(boolean, ProcessedConnection)->())?
	)->(ProcessedConnection);
	-- ^ Attempts to process the purchase of a product, with UserData and
	-- ReceiptInfo, for a particular Locker. Processing will not happen
	-- immediately; it will happen instead on the next call of
	-- ProductPurchaser:Update().
	--
	-- Executes the callback when the product has been processed and its effects
	-- have been written to DataStore (or when saving to DataStore failed /
	-- became impossible).
	-- 
	-- Behaves very similarly to Locker:WhenSaved(), so see that for details.
	--
	-- Side note: The "ReceptInfo" parameter is never actually used by the
	-- system, except for identifying products in logs. So technically it is safe
	-- to pass a "nil" ReceiptInfo parameter, and instead you can just put
	-- product identifying information into UserData instead. If you really want
	-- to.

	YieldUntilProcessed: (
		PP: ProductProcessor,
		UserData: any,
		ReceiptInfo: ReceiptInfo,
		Locker: LockerAny
	)->(boolean);
	-- ^ Attempts to process the purchase of a product, with UserData and
	-- ReceiptInfo, for a particular Locker. Processing will not happen
	-- immediately; it will happen instead on the next call of
	-- ProductPurchaser:Update().
	--
	-- Yields the running thread until the product has been processed and its
	-- effects have been written to DataStore (or when saving to DataStore failed
	-- / became impossible).
	--
	-- Behaves very similarly to Locker:YieldUntilSaved(), so see that for
	-- details.
	--
	-- Side note: Same caveat as ProductProcessor:WhenProcessed().

}
-- MARK: T ProductOp
-- These are the operations which must be supported by the user-defined
-- Process function for the ProductProcessor.
export type ProductOp =
	| "validate"
	-- ^ (Optional convention, never actually called by this library.) Can be
	-- used to check if the game is currently able to perform the "apply" op
	-- successfully. For example, it checks if the player is still alive, or if
	-- the gifting target player is still in the game. Returning any "applied"
	-- verdict means it's valid, any "cancelled" verdict means it's invalid.
	--
	-- Here is an example of how you'd use this convention:
	--[[
	local Verdict = ProductProcessor.Process("validate", UserData, ReceiptInfo, Locker)
	if Verdict == true or
		Verdict == "applied" or
		Verdict == "applied_saving_is_unnecessary"
	then
		Success = ProductProcessor:YieldUntilProcessed(UserData, ReceiptInfo, Locker)
	end
	--]]
	--
	-- To make this easier, you can use the ProductProcessor:Validate() helper
	-- function instead of checking the return values manually:
	--[[
	if ProductProcessor:Validate(UserData, ReceiptInfo, Locker) then
		Success = ProductProcessor:YieldUntilProcessed(UserData, ReceiptInfo, Locker)
	end
	--]]
	--
	| "apply"
	-- ^ Called when the effects of the product should be applied, e.g. adding
	-- currency to the player's save data, or changing something in-game. You can
	-- also use this to store records of the purchase in save data, or check for
	-- existing records to cancel processing. Two return values are expected:
	--
	-- ("apply", ...)->(ProductVerdict, ExtraLocker: Locker?)
	--
	-- Verdict (string, with booleans/nil aliases if you prefer): See type
	-- definition for ProductVerdict below for more info.
	--
	-- 	| "cancelled" | false | nil
	--    | "applied"   | true
	--    | "applied_saving_is_unnecessary"
	--
	-- ExtraLocker (Locker?): Optional, only relevant when Verdict="applied"|true.
	-- Return a different Locker which is affected by this product. We need to
	-- wait for this other Locker to save before considering the product
	-- successfully processed. If this extra Locker is not in a savable state
	-- (according to Locker.IsAvailable or PP.CanSaveProducts() if defined), then
	-- the product processing will be cancelled and a warning will be logged.
	--
	-- Useful for products which target another player, e.g. a "gift 100 coins to
	-- other player" product. DO NOT USE THIS FOR PROCESSING TRANSACTIONS BETWEEN
	-- PLAYERS, OR PRODUCTS WHICH AFFECT MORE THAN ONE LOCKER AT ONCE! This
	-- should be only used for products which affect a single Locker's SaveData
	-- at a time, just a different Locker than the purchaser's Locker. So it's
	-- good for "gift 100 coins to other player", but not "gift 100 coins to both
	-- yourself and another player".
	--
	-- (NOTE: All callbacks will always be for the purchaser's Locker, so this
	-- other Locker or player will need to be obtained and remembered manually,
	-- e.g. via the UserData argument.)
	--
	| "saved"
	-- ^ Called when the product has been confirmed saved, i.e., after "apply"
	-- has succeeded and all involved Lockers have been written to DataStore
	-- successfully. You can can return any ProductVerdict, it will be ignored.

-- MARK: T ProductVerdict
export type ProductVerdict =
	| nil
	| false
	| "cancelled"
	-- ^ Return one of these when the effects of the product could not be
	-- applied, so the processing will be fully cancelled. It will be the usage
	-- code's responsibility to start the processing process again at a later
	-- time if it wants to. The empty string is also supported as a dummy value
	-- with the same meaning.
	| true
	| "applied"
	-- ^ Return one of these when a product's effects have been applied
	-- successfully. The system will wait for the purchaser's Locker (and the
	-- extra Locker if provided) to be saved. If saving fails (e.g. Locker has
	-- released the session lock), processing will be cancelled. 
	| "applied_saving_is_unnecessary"
	-- ^ Return this when a product's effects have been applied successfully, and
	-- there is no need to wait for the purchaser's Locker (or the extra Locker)
	-- to be saved. So, the immediate force saving process will be skipped (but
	-- saving will still happen later when the Locker autosaves). Useful for
	-- transient, gameplay related products which don't need to be reliably
	-- saved, e.g. a "jumpscare player" product. This may also be useful in the
	-- case where a product has already been processed before and you are
	-- deduplicating the processing.

export type ReceiptInfo = {
	PurchaseId: string;
	PlayerId: number;
	ProductId: number;
	PlaceIdWherePurchased: number;
	CurrencySpent: number;
}

export type ProductProcessorJob = {
	UserData: any;
	ReceiptInfo: ReceiptInfo;
	Locker: LockerAny;
	SavedConnections: {SavedConnection<any>}?;
	ProcessedConnection: ProcessedConnection?;
}
export type ProcessedConnection = {
	ProductProcessor: ProductProcessor;
	Job: ProductProcessorJob;

	Callback: (thread | (Sent: boolean, Connection: ProcessedConnection)->())?;
	-- ^ This is the callback or thread which the user optionally provided, it
	-- will be called/resumed via task.defer() when 1) the product is applied &
	-- saved successfully or 2) the product application is cancelled or the save
	-- failed.

	Connected: boolean;
	Done: boolean;
	Success: boolean;

	Disconnect: (Connection: ProcessedConnection)->();
	Destroy: (Connection: ProcessedConnection)->();
	-- ^ These two methods are identical.
}

--
-- Internal Implementation
--

--
-- MARK: Internal types
--
export type LockerAcquisition = AsyncPcall & {
	ImportedWriteCount: number?;
	TransformContext: LockerAcquisitionTransformContext?;
};
export type LockerAcquisitionTransformContext = {
	Outcome: ("invalid_format" | "acquired_readonly" | "acquired")?;
	Header: Header?;
	SaveDataReadOnly: any?;
	SaveData: any?;
}
export type LockerSession = AsyncPcall & {
	ForceSave: boolean;
	ProcessedCommands: {[string]: boolean};
	Header: Header;
	LastSaveAt: number;
	AttemptCount: number;
	NextAttemptAt: number;
	TransformSaveGen: number?;
	TransformContext: LockerSessionTransformContext?;
};
export type LockerSessionTransformContext = {
	Outcome: ("session_lost" | "session_released" | "saved")?;
	Header: Header?;
	ForgetCommands: {[string]: boolean}?;
}
-- The Header is what actually gets stored in the save data.
export type Header = {
	SessionLockerVersion: number;
	SessionLock: Lock?;
	SessionCount: number;
	WriteCount: number;
	Commands: {Command}?;
	-- This is the actual save data which usage code interacts with.
	Data: any?;
}
-- MARK: > AsyncPcall
-- (Partial import from my RobloxUtils library.)
export type AsyncPcall = {
	Thread: thread?;
	Result: AsyncPcallResult?;
	Signal: ((AsyncPcall)->())?;
}
export type AsyncPcallResult = {
	Success: boolean;
	-- Only set if Success == false, otherwise will be nil. This isn't actually
	-- guaranteed to be a string (it may be a LogServiceError), but for most
	-- intents and purposes it will be. You should always call tostring() on it
	-- just in case however.
	Message: string;
	Values: {any};
}
local function AsyncPcallThread<T...,U...>(
	AP: AsyncPcall,
	Function: (T...)->(U...),
	...: T...
)
	local Values = {}
	local Success, Message = pcall(function(...)
		Values = {Function(...)}
	end, ...)
	AP.Thread = nil
	AP.Result = {
		Success = Success;
		Message = Message :: any;
		Values = Values;
	}
	if AP.Signal then
		AP.Signal(AP)
	end
end
local function AsyncPcallSpawn<T...,U...>(
	AP: AsyncPcall,
	Function: (T...)->(U...),
	...: T...
)
	local Thread = coroutine.create(AsyncPcallThread)
	AP.Thread = Thread
	task.spawn(Thread, AP, Function, ...)
end
-- MARK: > Session Lock
export type Lock = {
	PlaceId: number;
	JobId: string;
	LockId: number;
	UpdatedAt: number;
}
local SessionLockRNG = Random.new()
local function SessionLockCreate(): Lock
	return {
		PlaceId = game.PlaceId;
		JobId = game.JobId;
		LockId = SessionLockRNG:NextInteger(0, 2^32-1);
		UpdatedAt = os.time();
	}
end
local function SessionLockEqual(A: Lock, B: Lock)
	return
		(A.PlaceId == B.PlaceId) and
		(A.JobId == B.JobId) and
		(A.LockId == B.LockId) and
		(A.UpdatedAt == B.UpdatedAt)
end

-- MARK: Locker
local function LockerLogUserError(Locker: LockerAny, Message: string, MessageContext: {[string]: any})
	if Locker.LogUserError then
		Locker.LogUserError(Locker, Locker.Context, Message, MessageContext)
	else
		LogService:Warn("[SessionLocker] "..Message, MessageContext)
	end
end
local function LockerLogDataStoreError(Locker: LockerAny, Message: string, MessageContext: {[string]: any}, AttemptCount)
	if Locker.LogDataStoreError then
		Locker.LogDataStoreError(Locker, Locker.Context, Message, MessageContext, AttemptCount)
	else
		LogService:Warn("[SessionLocker] "..Message, MessageContext)
	end
end
local function LockerWatchLifecycle(Locker: LockerAny, Event: LifecycleEvent, SaveData: any?)
	if Locker.WatchLifecycle then
		local Success, Message = pcall(function()
			Locker.WatchLifecycle(Locker, Locker.Context, Event, SaveData)
		end)
		if not Success then
			LockerLogUserError(Locker, "Locker.WatchLifecycle callback for event {LifecycleEvent} threw error: {Message}", {
				Traceback = debug.traceback();
				Message = Message;
				LifecycleEvent = Locker.State;
				SaveData = SaveData;
			})
		end
	end
end
local function LockerUpdateState(Locker: LockerAny)
	Locker.IsIdling    = (Locker.State == "state_idling")

	Locker.IsReadOnly  = (Locker.State == "state_acquiring_readonly")
	Locker.IsRejected  = (Locker.State == "state_acquiring_rejected")
	Locker.IsAcquiring = (Locker.State == "state_acquiring") or Locker.IsReadOnly or Locker.IsRejected
	-- ^ These are all "acquiring" states, so they all make Locker.IsAcquiring = true.

	Locker.IsAvailable = (Locker.State == "state_available")
	Locker.IsDeleted   = (Locker.State == "state_deleted")
end
local function LockerEnterState(Locker: LockerAny, State: LifecycleEvent)
	if Locker.State ~= State then
		Locker.State = State
		LockerUpdateState(Locker)
		LockerWatchLifecycle(Locker, State)
	end
end
local function LockerFailSaveConnections(Locker: LockerAny)
	for _, Connection in Locker.SavedConnections do
		Connection.Connected = false
		Connection.Done = true
		Connection.Success = true
		if Connection.Callback then
			task.defer(Connection.Callback, false, Connection)
		end
	end
	table.clear(Locker.SavedConnections)
end

-- MARK: > Locker New
local LockerMeta: LockerAny =
	(function() local C = {}; C.__index = C; return C; end)() :: any
function SessionLocker.LockerNew(): LockerAny
	local Locker = {} :: LockerAny

	Locker.SessionExpiry = 5*60
	Locker.SessionMaintainPeriod = 2.5*60
	Locker.RequestRetryCooldownMin = 1
	Locker.RequestRetryCooldownMax = 10
	Locker.CanAcquireReadOnlyData = false

	Locker.SaveGen = 0
	Locker.SaveGenAcquired = 0
	Locker.SaveGenCommitted = 0
	Locker.State = "state_idling"
	Locker.IsMounted = false
	LockerUpdateState(Locker)
	Locker.InUse = {}
	Locker.InUseStealing = {}
	Locker.SavedConnections = {}
	Locker.AcquisitionNextAttemptAt = -math.huge
	Locker.AcquisitionAttemptCount = 0
	setmetatable(Locker :: any, LockerMeta :: any)
	return Locker
end
function LockerMeta.Derive(Template: LockerAny): LockerAny
	local Locker = {} :: LockerAny

	Locker.SessionExpiry = Template.SessionExpiry
	Locker.SessionMaintainPeriod = Template.SessionMaintainPeriod
	Locker.RequestRetryCooldownMin = Template.RequestRetryCooldownMin
	Locker.RequestRetryCooldownMax = Template.RequestRetryCooldownMax
	Locker.CanAcquireReadOnlyData = Template.CanAcquireReadOnlyData

	Locker.DataStore = Template.DataStore
	Locker.Key = Template.Key
	Locker.AssociatedUserIds = Template.AssociatedUserIds
	Locker.Context = Template.Context

	Locker.ExportSaveDataCopy = Template.ExportSaveDataCopy
	Locker.ImportSaveData = Template.ImportSaveData
	Locker.TransformSaveData = Template.TransformSaveData
	Locker.UpdateAsync = Template.UpdateAsync
	Locker.WatchLifecycle = Template.WatchLifecycle
	Locker.ProcessCommand = Template.ProcessCommand
	Locker.MigrateOldToLocker = Template.MigrateOldToLocker

	Locker.SaveGen = 0
	Locker.SaveGenAcquired = 0
	Locker.SaveGenCommitted = 0
	Locker.State = "state_idling"
	Locker.IsMounted = false
	LockerUpdateState(Locker)
	Locker.InUse = {}
	Locker.InUseStealing = {}
	Locker.SavedConnections = {}
	Locker.AcquisitionNextAttemptAt = -math.huge
	Locker.AcquisitionAttemptCount = 0
	setmetatable(Locker :: any, LockerMeta :: any)
	return Locker
end
local FieldValidationList: {{any}} = {
	{"SessionExpiry",           false,  "number",   "- SessionExpiry number (seconds)"};
	{"SessionMaintainPeriod",   false,  "number",   "- SessionMaintainPeriod number (seconds)"};
	{"RequestRetryCooldownMin", false,  "number",   "- RequestRetryCooldownMin number (seconds)"};
	{"RequestRetryCooldownMax", false,  "number",   "- RequestRetryCooldownMax number (seconds)"};
	{"CanAcquireReadOnlyData",  false,  "boolean",  "- CanAcquireReadOnlyData bool"};
	{"DataStore",               false,  nil,        "- DataStore object"};
	{"Key",                     false,  "string",   "- Key (must be a string)"};
	{"AssociatedUserIds",       true,   "table",    "- AssociatedUserIds (array of ints)"};
	{"ExportSaveDataCopy",      false,  "function", "- ExportSaveDataCopy function"};
	{"ImportSaveData",          true,   "function", "- ImportSaveData function"};
	{"TransformSaveData",       true,   "function", "- TransformSaveData function"};
	{"UpdateAsync",             true,   "function", "- UpdateAsync function"};
	{"WatchLifecycle",          true,   "function", "- WatchLifecycle function"};
	{"ProcessCommand",          true,   "function", "- ProcessCommand function"};
	{"MigrateOldToLocker",      true,   "function", "- MigrateOldToLocker function"};
	{"LogUserError",            true,   "function", "- LogUserError function"};
	{"LogDataStoreError",       true,   "function", "- LogDataStoreError function"};
}
function LockerMeta.Init(Locker: LockerAny)
	local Invalid = {}
	for _, Entry in FieldValidationList do
		local Key = Entry[1]
		local CanBeNil = Entry[2]
		local Type = Entry[3]
		local Message = Entry[4]
		local Value = Locker[Key]
		if ((Value == nil) and (not CanBeNil)) or
			((Type) and (type(Value) ~= Type))
		then
			Invalid[#Invalid+1] = Message
		end
	end
	if Invalid[1] then
		LogService:Error("Locker:Init() - Locker has missing or invalid user-defined fields: {InvalidFields}", {
			Traceback = debug.traceback();
			InvalidFields = "\n"..table.concat(Invalid, "\n");
		})
	end
end
function LockerMeta.MarkShouldAcquire(Locker: LockerAny, Id: any?)
	local IdReal = if Id ~= nil then Id else "__SessionLockerDefaultId"
	Locker.InUse[IdReal] = true
end
function LockerMeta.MarkShouldRelease(Locker: LockerAny, Id: any?)
	local IdReal = if Id ~= nil then Id else "__SessionLockerDefaultId"
	Locker.InUse[IdReal] = nil
	Locker.InUseStealing[IdReal] = nil
end
function LockerMeta.MarkShouldSteal(Locker: LockerAny, Id: any?, ShouldSteal: boolean, SilenceWarning: boolean?)
	local IdReal = if Id ~= nil then Id else "__SessionLockerDefaultId"
	if Locker.InUse[IdReal] then
		Locker.InUseStealing[IdReal] = if ShouldSteal then true else nil :: any
	elseif not SilenceWarning then
		LogService:Warn("Locker:MarkShouldSteal() - Locker has not been marked as \"should acquire\" for this Id: {Id}. You may need to call Locker:MarkShouldAcquire() first, or you may have a stale reference after Locker:MarkShouldRelease() has been called.", {
			Traceback = debug.traceback();
			Id = IdReal;
		})
	end
end
function LockerMeta.MarkShouldSaveNow(Locker: LockerAny)
	if Locker.State == "state_available" then
		local Session = Locker.Session
		if Session then
			Session.ForceSave = true
		end
	end
end
function LockerMeta.MarkDeleted(Locker: LockerAny)
	if Locker.State ~= "state_deleted" then
		if Locker.State ~= "state_idling" then
			LogService:Warn("Locker:MarkDeleted() - Attempted to mark Locker as deleted while it was not in state_idling!", {
				Traceback = debug.traceback();	
			})
		elseif next(Locker.InUse) ~= nil then
			LogService:Warn("Locker:MarkDeleted() - Attempted to mark Locker as deleted while it was still in use!", {
				Traceback = debug.traceback();	
			})
		else
			assert(not Locker.Acquisition)
			assert(not Locker.Session)
			assert(not Locker.IsMounted)
			LockerEnterState(Locker, "state_deleted")
		end
	end
end
-- MARK: > Locker Commands
function LockerMeta.GetPendingCommands(Locker: LockerAny): {Command}
	local Commands = {}
	if Locker.State == "state_available" then
		local Session = Locker.Session
		if Session and Session.Header.Commands then
			Commands = table.clone(Session.Header.Commands)
		end
	end
	return Commands
end
function LockerMeta.TryProcessCommand(Locker: LockerAny, Command: Command): boolean
	local Processed = false
	if Locker.State == "state_available" then
		local Session = Locker.Session
		if Session then
			local Commands = Session.Header.Commands
			if Commands then
				local FoundIndex
				local FoundCommand
				for ThisIndex, ThisCommand in Commands do
					if ThisCommand._Id == Command._Id then
						FoundCommand = ThisCommand
						FoundIndex = ThisIndex
						break
					end
				end
				if FoundCommand then
					if Locker.ProcessCommand then
						local Success, Message = pcall(function()
							Processed = Locker.ProcessCommand(Locker, Locker.Context, Command)
						end)
						if not Success then
							Processed = false
							LockerLogUserError(Locker, "Locker.ProcessCommand callback for DataStore {DataStore} key {Key} command {CommandId} threw error: {Message}", {
								Traceback = debug.traceback();
								DataStore = Locker.DataStore;
								Key = Locker.Key;
								CommandId = Command._Id;
								Message = Message;
							})
						end
						if Processed then
							table.remove(Commands, FoundIndex)
							Session.ProcessedCommands[Command._Id] = true
						end
					end
				end
			end
		end
	end
	return Processed
end

-- MARK: > Locker Waiting

local SavedConnectionMeta: SavedConnection<any> =
	(function() local C = {}; C.__index = C; return C; end)() :: any
function SavedConnectionMeta.Disconnect(Connection: SavedConnection<any>)
	if Connection.Connected then
		Connection.Connected = false
		local Array = Connection.Locker.SavedConnections
		local Index = table.find(Array, Connection)
		if Index then
			table.remove(Array, Index)
		end
	end
end
SavedConnectionMeta.Destroy = SavedConnectionMeta.Disconnect

function LockerMeta.WhenSaved(
	Locker: LockerAny,
	Callback: (((Saved: boolean, Connection: SavedConnection<any>)->()) | thread)?,
	SaveGen: number?
): SavedConnection<any>
	local SaveGenReal = if SaveGen then math.floor(SaveGen) else Locker.SaveGen
	local Connection = {} :: SavedConnection<any>
	Connection.Locker = Locker
	Connection.SaveGen = SaveGenReal
	Connection.Callback = Callback
	setmetatable(Connection :: any, SavedConnectionMeta :: any)
	if Locker.State == "state_deleted" then
		LogService:Warn("Locker:WhenSaved() - Cannot wait for a save generation on a Locker that has been deleted!", {
			Traceback = debug.traceback();
		})
		Connection.Connected = false
		Connection.Done = true
		Connection.Success = false
		if Connection.Callback then
			task.defer(Connection.Callback, Connection.Success, Connection)
		end
	elseif Locker.SaveGenAcquired > SaveGenReal then
		LogService:Warn("Locker:WhenSaved() - Cannot wait for a save generation {SaveGenDesired} which is older than the current session's earliest save generation {SaveGenAcquired}!", {
			Traceback = debug.traceback();
			SaveGenDesired = SaveGenReal;
			SaveGenAcquired = Locker.SaveGenAcquired;
		})
		Connection.Connected = false
		Connection.Done = true
		Connection.Success = false
		if Connection.Callback then
			task.defer(Connection.Callback, Connection.Success, Connection)
		end
	elseif Locker.SaveGen < SaveGenReal then
		LogService:Warn("Locker:WhenSaved() - Cannot wait for a save generation {SaveGenDesired} which is newer than the current save generation {SaveGenCurrent}!", {
			Traceback = debug.traceback();
			SaveGenDesired = SaveGenReal;
			SaveGenCurrent = Locker.SaveGen;
		})
		Connection.Connected = false
		Connection.Done = true
		Connection.Success = false
		if Connection.Callback then
			task.defer(Connection.Callback, Connection.Success, Connection)
		end
	elseif Locker.SaveGenCommitted <= SaveGenReal then
		Connection.Connected = false
		Connection.Done = true
		Connection.Success = true
		if Connection.Callback then
			task.defer(Connection.Callback, Connection.Success, Connection)
		end
	elseif
		Locker.State == "state_idling" or
		Locker.State == "state_acquiring" or
		Locker.State == "state_acquiring_rejected"
	then
		-- We don't warn here because it will probably be a common occurrence. The
		-- natural outcome of calling this while the locker does not have any
		-- "active" data is that all data will be considered unsavable.
		Connection.Connected = false
		Connection.Done = true
		Connection.Success = false
		if Connection.Callback then
			task.defer(Connection.Callback, Connection.Success, Connection)
		end
	else
		Connection.Connected = true
		Connection.Done = false
		Connection.Success = false
		table.insert(Locker.SavedConnections, Connection)
	end
	return Connection
end
function LockerMeta.YieldUntilSaved(Locker: LockerAny, SaveGen: number?): (boolean)
	local Saved
	local SaveGenReal = if SaveGen then math.floor(SaveGen) else Locker.SaveGen
	if Locker.State == "state_deleted" then
		LogService:Warn("Locker:YieldUntilSaved() - Cannot wait for a save generation on a Locker that has been deleted!", {
			Traceback = debug.traceback();
		})
		Saved = false
	elseif Locker.SaveGenAcquired > SaveGenReal then
		LogService:Warn("Locker:YieldUntilSaved() - Cannot wait for a save generation {SaveGenDesired} which is older than the current session's earliest save generation {SaveGenAcquired}!", {
			SaveGenDesired = SaveGenReal;
			SaveGenAcquired = Locker.SaveGenAcquired;
			Traceback = debug.traceback();
		})
		Saved = false
	elseif Locker.SaveGen < SaveGenReal then
		LogService:Warn("Locker:YieldUntilSaved() - Cannot wait for a save generation {SaveGenDesired} which is newer than the current save generation {SaveGenCurrent}!", {
			Traceback = debug.traceback();
			SaveGenDesired = SaveGenReal;
			SaveGenCurrent = Locker.SaveGen;
		})
		Saved = false
	elseif
		Locker.State == "state_idling" or
		Locker.State == "state_acquiring" or
		Locker.State == "state_acquiring_rejected"
	then
		-- We don't warn here because it will probably be a common occurrence. The
		-- natural outcome of calling this while the locker does not have any
		-- "active" data is that all data will be considered unsavable.
		Saved = false
	elseif Locker.SaveGenCommitted <= SaveGenReal then
		Saved = true
	else
		local Connection = {} :: SavedConnection<any>
		Connection.Locker = Locker
		Connection.SaveGen = SaveGenReal
		Connection.Callback = coroutine.running()
		Connection.Connected = true
		Connection.Done = false
		Connection.Success = false
		setmetatable(Connection :: any, SavedConnectionMeta :: any)
		table.insert(Locker.SavedConnections, Connection)
		Saved = coroutine.yield()
	end
	return Saved
end

-- MARK: Locker Update
function LockerMeta.Update(Locker: LockerAny, TimeNow: number): boolean
	while true do
		if Locker.State == "state_deleted" then
			LogService:Warn("Locker:Update() - Locker should never be used after it has been marked as deleted!", {
				Traceback = debug.traceback();	
			})
			break
		elseif not Locker.Session then
			local Acquisition = Locker.Acquisition
			if not Acquisition then
				-- We cannot begin a new load, so we are idling now.
				if next(Locker.InUse) == nil then
					LockerEnterState(Locker, "state_idling")
					break
				-- We can begin a new load, so let's start it.
				else
					Locker.Acquisition = {}
					LockerEnterState(Locker, "state_acquiring")
				end

			-- Release the readonly data when appropriate.
			elseif
				(Locker.State == "state_acquiring_readonly") and
				((not Locker.CanAcquireReadOnlyData) or (next(Locker.InUse) == nil))
			then
				LockerFailSaveConnections(Locker)
				-- We only call "unmounted" once.
				if Locker.IsMounted then
					Locker.IsMounted = false
					LockerWatchLifecycle(Locker, "unmounted")
				end
				Acquisition.ImportedWriteCount = nil
				LockerEnterState(Locker, "state_acquiring")

			-- Wait for acquisition thread to finish.
			elseif Acquisition.Thread then
				break

			-- MARK: > Locker Acquire Result
			-- Handle the result.
			elseif Acquisition.Result then
				local Result = Acquisition.Result
				local TransformContext = assert(Acquisition.TransformContext)
				Acquisition.Result = nil
				Acquisition.TransformContext = nil

				if (not Result.Success) or
					(not TransformContext.Outcome) or
					(TransformContext.Outcome == "invalid_format")
				then
					Locker.AcquisitionNextAttemptAt = TimeNow + math.min(
						Locker.RequestRetryCooldownMax,
						Locker.RequestRetryCooldownMin*(2^Locker.AcquisitionAttemptCount))
					Locker.AcquisitionAttemptCount += 1
					if not Result.Success then
						LockerLogDataStoreError(Locker, "Request failed for DataStore {DataStore} key {Key} with error: {Message}", {
							DataStore = Locker.DataStore;
							Key = Locker.Key;
							Message = Result.Message;
							Kind = "acquisition";
						}, Locker.AcquisitionAttemptCount)
					end
					-- We maintain whatever state we were in before.
					assert(
						(Locker.State == "state_acquiring") or
						(Locker.State == "state_acquiring_readonly"))
				
				elseif TransformContext.Outcome == "acquired_read_only" then
					assert(TransformContext.Header)

					if not Locker.CanAcquireReadOnlyData then
						Locker.AcquisitionNextAttemptAt = TimeNow + math.min(
							Locker.RequestRetryCooldownMax,
							Locker.RequestRetryCooldownMin*(2^Locker.AcquisitionAttemptCount))
						Locker.AcquisitionAttemptCount += 1
						-- We maintain the state we were in before (in this case,
						-- it should be "state_acquiring" always).
						assert(Locker.State == "state_acquiring")

					else
						-- If we get readonly data, we continue doing the
						-- exponential backoff since we don't want to spam too many
						-- requests.
						Locker.AcquisitionNextAttemptAt = TimeNow + math.min(
							Locker.RequestRetryCooldownMax,
							Locker.RequestRetryCooldownMin*(2^Locker.AcquisitionAttemptCount))
						Locker.AcquisitionAttemptCount += 1
						
						-- Avoid redundantly importing the same data over and over
						-- again if the new Header's WriteCount is the same as the
						-- old Header's WriteCount (which we can use with decent
						-- confidence to determine that no changes have been made
						-- to the data since we last loaded it).
						local WriteCount = TransformContext.Header.WriteCount
						if (not Locker.IsMounted) or
							(not Acquisition.ImportedWriteCount) or
							(Acquisition.ImportedWriteCount ~= WriteCount)
						then
							Acquisition.ImportedWriteCount = WriteCount

							-- Any time we try to import new save data we will
							-- increment the SaveGen, even if the data will end up
							-- rejected.
							Locker.SaveGen += 1
							Locker.SaveGenAcquired = Locker.SaveGen
							Locker.SaveGenCommitted = Locker.SaveGen-1
							local SaveData = TransformContext.Header.Data
							if Locker.ImportSaveData then
								local Success, Message = pcall(function()
									SaveData = Locker.ImportSaveData(Locker, Locker.Context, SaveData, true)
								end)
								if not Success then
									SaveData = nil
									LockerLogUserError(Locker, "Locker.ImportSaveData callback for DataStore {DataStore} key {Key} threw error: {Message}", {
										Traceback = debug.traceback();
										DataStore = Locker.DataStore;
										Key = Locker.Key;
										Message = Message;
										ReadOnlyData = true;
									})
								end
							end
							LockerEnterState(Locker, "state_acquiring_readonly")
							if SaveData == nil  then
								-- We only call "unmounted" once.
								if Locker.IsMounted then
									Locker.IsMounted = false
									LockerWatchLifecycle(Locker, "unmounted")
								end
							else
								-- Any time we get new data, we call "mounted".
								Locker.IsMounted = true
								LockerWatchLifecycle(Locker, "mounted", SaveData)
							end
						end
					end
				else
					assert(TransformContext.Outcome == "acquired")
					assert(TransformContext.Header)
					
					-- We avoid retaining a reference to the data in the
					-- header.
					local SaveData = TransformContext.Header.Data
					TransformContext.Header.Data = nil

					Locker.AcquisitionAttemptCount = 0
					Locker.Acquisition = nil
					local Session = {
						ForceSave = false;
						ProcessedCommands = {};
						Header = TransformContext.Header;
						LastSaveAt = TimeNow;
						AttemptCount = 0;
						NextAttemptAt = -math.huge;
					}
					Locker.Session = Session

					-- Any time we try to import new save data we will increment
					-- the SaveGen, even if the data will end up rejected.
					Locker.SaveGen += 1
					Locker.SaveGenAcquired = Locker.SaveGen
					Locker.SaveGenCommitted = Locker.SaveGen-1
					if Locker.ImportSaveData then
						local Success, Message = pcall(function()
							SaveData = Locker.ImportSaveData(Locker, Locker.Context, SaveData, false)
						end)
						if not Success then
							SaveData = nil
							LockerLogUserError(Locker, "Locker.ImportSaveData callback for DataStore {DataStore} key {Key} threw error: {Message}", {
								Traceback = debug.traceback();
								DataStore = Locker.DataStore;
								Key = Locker.Key;
								Message = Message;
								ReadOnlyData = false;
							})
						end
					end
					if SaveData == nil then
						LockerEnterState(Locker, "state_acquiring_rejected")
						LockerWatchLifecycle(Locker, "acquired")
						-- We only call "unmounted" once.
						if Locker.IsMounted then
							Locker.IsMounted = false
							LockerWatchLifecycle(Locker, "unmounted")
						end
					else
						LockerEnterState(Locker, "state_available")
						LockerWatchLifecycle(Locker, "acquired")
						-- Any time we get new data, we call "mounted".
						Locker.IsMounted = true
						LockerWatchLifecycle(Locker, "mounted", SaveData)

						if Session.Header.Commands then
							local LocalCommands = {} :: {Command}
							local ProcessedCommands = {}

							for _, ImportedCommand in Session.Header.Commands do
								local Found = false
								for _, LocalCommand in LocalCommands do
									if LocalCommand._Id == ImportedCommand._Id then
										Found = true
										break
									end
								end
								if not Found then
									local ProcessFunction = Locker.ProcessCommand
									if not ProcessFunction then
										LocalCommands[#LocalCommands+1] = ImportedCommand
									else
										local Processed
										local Success, Message = pcall(function()
											Processed = ProcessFunction(Locker, Locker.Context, ImportedCommand)
										end)
										if not Success then
											Processed = false
											LockerLogUserError(Locker, "Locker.ProcessCommand callback for DataStore {DataStore} key {Key} command {CommandId} threw error: {Message}", {
												Traceback = debug.traceback();
												DataStore = Locker.DataStore;
												Key = Locker.Key;
												CommandId = ImportedCommand._Id;
												Message = Message;
											})
										end
										if Processed then
											Session.ProcessedCommands[ImportedCommand._Id] = true
											ProcessedCommands[#ProcessedCommands+1] = ImportedCommand
										else
											LocalCommands[#LocalCommands+1] = ImportedCommand
										end
									end
								end
							end

							Session.Header.Commands = if LocalCommands[1] then LocalCommands else nil
							-- @SLTODO Inform user about AddedCommands and ProcessedCommands?
						end
					end
				end
			
			-- Cancel the acquisition.
			elseif next(Locker.InUse) == nil then
				Locker.Acquisition = nil

			-- Wait until we can begin the next acquisition.
			elseif Locker.AcquisitionNextAttemptAt > TimeNow then
				break
			
			-- MARK: > Locker Acquire Begin
			-- Begin the next acquisition.
			else
				local TransformContext = {}
				Acquisition.TransformContext = TransformContext

				local IsStealing = (next(Locker.InUseStealing) ~= nil)

				local function TransformFunction(Header: Header, KeyInfo: DataStoreKeyInfo)
					table.clear(TransformContext)

					local Cancel = false
					if Header == nil then
						Header = {
							SessionLockerVersion = 1;
							SessionCount = 0;
							SessionLock = nil;
							WriteCount = 0;
							Commands = nil;
							Data = nil;
						}
					-- If the header doesn't match the session locker format, we
					-- migrate it to the session locker format if possible. If
					-- migration fails, or there isn't a migration function, then
					-- we just treat the data as invalid and prevent taking a
					-- lock.
					elseif
						(type(Header) ~= "table") or
						(type(Header.SessionLockerVersion) ~= "number") or
						((Header.SessionLock ~= nil) and (type(Header.SessionLock) ~= "table"))
					then
						local MigratedData = nil
						if Locker.MigrateOldToLocker then
							local Success, Message = pcall(function()
								MigratedData = Locker.MigrateOldToLocker(Locker, Locker.Context, Header, KeyInfo)
							end)
							if not Success then
								MigratedData = nil
								LockerLogUserError(Locker, "Locker.MigrateOldToLocker callback for DataStore {DataStore} key {Key} threw error: {Message}", {
									Traceback = debug.traceback();
									DataStore = Locker.DataStore;
									Key = Locker.Key;
									Message = Message;
								})
							end
						end
						if not MigratedData then
							Cancel = true
						else
							Header = {
								SessionLockerVersion = 1;
								-- If data was migrated from a different system then
								-- we set the SessionCount = 1.
								SessionCount = 1;
								SessionLock = nil;
								WriteCount = 0;
								Commands = nil;
								Data = MigratedData;
							}
						end
					end
					if Cancel then
						TransformContext.Outcome = "invalid_format"
					else
						if Locker.TransformSaveData then
							local CanAcquireLock, NewData
							local Success, Message = pcall(function()
								CanAcquireLock, NewData = Locker.TransformSaveData(Locker, Locker.Context, Header.Data)
							end)
							if not Success then
								Cancel = true
								LockerLogUserError(Locker, "Locker.TransformSaveData callback for DataStore {DataStore} key {Key} threw error: {Message}", {
									Traceback = debug.traceback();
									DataStore = Locker.DataStore;
									Key = Locker.Key;
									Message = Message;
								})
							elseif not CanAcquireLock then
								Cancel = true
							else
								-- @SLTODO Maybe we need to warn about possible data
								-- corruption, if we're returning nil?
								Header.Data = NewData
							end
						end
						-- If save data transform failed, we just have to cancel
						-- the request.
						if Cancel then
							TransformContext.Outcome = "invalid_format"

						elseif
							(Header.SessionLock) and
							(os.time() < (
								(if type(Header.SessionLock.UpdatedAt) ~= "number" then -math.huge else Header.SessionLock.UpdatedAt) +
								Locker.SessionExpiry
							)) and
							(not IsStealing)
						then
							Cancel = true
							TransformContext.Outcome = "acquire_read_only"
							TransformContext.Header = Header
						
						else
							Header.SessionCount =
								(if type(Header.SessionCount) == "number" then Header.SessionCount else 0) + 1
							Header.WriteCount =
								(if type(Header.WriteCount) == "number" then Header.WriteCount else 0) + 1
							Header.SessionLock = SessionLockCreate()
							TransformContext.Outcome = "acquire"
							TransformContext.Header = Header
						end
					end

					return
						if Cancel then nil else Header,
						if Cancel then nil else Locker.AssociatedUserIds
				end
				if Locker.UpdateAsync then
					AsyncPcallSpawn(Acquisition,
						Locker.UpdateAsync,
						Locker,
						Locker.Context,
						TransformFunction,
						math.huge)
				else
					AsyncPcallSpawn(Acquisition,
						Locker.DataStore.UpdateAsync,
						Locker.DataStore,
						Locker.Key,
						TransformFunction)
				end
			end

		else
			local Session = Locker.Session

			-- Wait for a request to finish.
			if Session.Thread then
				break

			-- MARK: > Locker Save Result
			-- Handle the result.
			elseif Session.Result then
				local Result = Session.Result
				local TransformContext = assert(Session.TransformContext)
				local TransformSaveGen = assert(Session.TransformSaveGen)
				Session.Result = nil
				Session.TransformContext = nil
				Session.TransformSaveGen = nil

				if not Result.Success or not TransformContext.Outcome then
					Session.NextAttemptAt = TimeNow + math.min(
						Locker.RequestRetryCooldownMax,
						Locker.RequestRetryCooldownMin*(2^Session.AttemptCount))
					Session.AttemptCount += 1
					if not Result.Success then
						LockerLogDataStoreError(Locker, "Request failed for DataStore {DataStore} key {Key} with error: {Message}", {
							DataStore = Locker.DataStore;
							Key = Locker.Key;
							Message = Result.Message;
							Kind = "session";
						}, Session.AttemptCount)
					end
				else
					Session.AttemptCount = 0
					if TransformContext.Outcome == "session_lost" then
						Locker.Session = nil
						if Locker.State == "state_acquiring_rejected" then
							Locker.AcquisitionNextAttemptAt = TimeNow + Locker.RequestRetryCooldownMax
						end
						LockerFailSaveConnections(Locker)
						LockerWatchLifecycle(Locker, "released_lost")
						LockerWatchLifecycle(Locker, "released")
						-- We only call "unmounted" once.
						if Locker.IsMounted then
							Locker.IsMounted = false
							LockerWatchLifecycle(Locker, "unmounted")
						end
					else
						assert(TransformContext.Header)

						-- Update save generation and execute save connections.
						Locker.SaveGenCommitted = TransformSaveGen
						local Index = 1
						while true do
							local Connection = Locker.SavedConnections[Index]
							if not Connection then
								break
							elseif Connection.SaveGen > TransformSaveGen then
								Index += 1
							else
								table.remove(Locker.SavedConnections, Index)
								Connection.Connected = false
								Connection.Done = true
								Connection.Success = true
								if Connection.Callback then
									task.defer(Connection.Callback, true, Connection)
								end
							end
						end

						-- Clear out all commands whose consequences we have
						-- succesfully saved.
						if TransformContext.ForgetCommands then
							for Id in TransformContext.ForgetCommands do
								Session.ProcessedCommands[Id] = nil
							end
						end

						-- Merge new commands we don't know about into our local copy
						-- of the header, and attempt to process them.
						local ImportedCommands = TransformContext.Header.Commands
						if ImportedCommands then
							local LocalCommands = Session.Header.Commands or {} :: {Command}
							local AddedCommands = {}
							local ProcessedCommands = {}

							for _, ImportedCommand in ImportedCommands do
								local Found = false
								for _, LocalCommand in LocalCommands do
									if LocalCommand._Id == ImportedCommand._Id then
										Found = true
										break
									end
								end
								if not Found then
									local ProcessFunction = Locker.ProcessCommand
									if not ProcessFunction then
										AddedCommands[#AddedCommands+1] = ImportedCommand
										LocalCommands[#LocalCommands+1] = ImportedCommand
									else
										local Processed
										local Success, Message = pcall(function()
											Processed = ProcessFunction(Locker, Locker.Context, ImportedCommand)
										end)
										if not Success then
											Processed = false
											LockerLogUserError(Locker, "Locker.ProcessCommand callback for DataStore {DataStore} key {Key} command {CommandId} threw error: {Message}", {
												Traceback = debug.traceback();
												DataStore = Locker.DataStore;
												Key = Locker.Key;
												CommandId = ImportedCommand._Id;
												Message = Message;
											})
										end
										if Processed then
											Session.ProcessedCommands[ImportedCommand._Id] = true
											ProcessedCommands[#ProcessedCommands+1] = ImportedCommand
										else
											AddedCommands[#AddedCommands+1] = ImportedCommand
											LocalCommands[#LocalCommands+1] = ImportedCommand
										end
									end
								end
							end

							Session.Header.Commands = if LocalCommands[1] then LocalCommands else nil
							-- @SLTODO Inform user about AddedCommands and ProcessedCommands?
						end

						if TransformContext.Outcome == "session_released" then
							Locker.Session = nil
							if Locker.State == "state_acquiring_rejected" then
								Locker.AcquisitionNextAttemptAt = TimeNow + Locker.RequestRetryCooldownMax
							end
							LockerFailSaveConnections(Locker)
							LockerWatchLifecycle(Locker, "released_graceful")
							LockerWatchLifecycle(Locker, "released")
							-- We only call "unmounted" once.
							if Locker.IsMounted then
								Locker.IsMounted = false
								LockerWatchLifecycle(Locker, "unmounted")
							end
						else
							assert(TransformContext.Outcome == "saved")
							assert(TransformContext.Header)
							assert(TransformContext.Header.SessionLock)

							-- We avoid retaining a reference to the data in the
							-- header.
							TransformContext.Header.Data = nil

							Session.Header = TransformContext.Header
							Session.LastSaveAt = TimeNow
						end
					end
				end
			
			-- Wait until we can start another save attempt.
			elseif Session.NextAttemptAt > TimeNow then
				break
				
			-- MARK: > Locker Save Begin
			-- Maintain & release the session.
			else
				local BeginNextSave = false
				local CanSaveNewData = true
				-- Session lock is rejected, we need to release it.
				if Locker.State == "state_acquiring_rejected" then
					BeginNextSave = true
					CanSaveNewData = false
				-- Locker is in use, we only save it on autosaves or forced saves.
				elseif next(Locker.InUse) ~= nil then
					if ((TimeNow - Session.LastSaveAt) > Locker.SessionMaintainPeriod) or
						Session.ForceSave
					then
						BeginNextSave = true
					end
				-- Nobody is using the locker, we need to release it.
				else
					BeginNextSave = true
				end
				if not BeginNextSave then
					break
				else
					local SaveData = nil
					local ExportSuccess = true
					if CanSaveNewData then
						if not Locker.ExportSaveDataCopy then
							CanSaveNewData = false
							LockerLogUserError(Locker, "Locker.ExportSaveDataCopy callback for DataStore {DataStore} key {Key} is missing. It must be provided in order to save data.", {
								Traceback = debug.traceback();
								DataStore = Locker.DataStore;
								Key = Locker.Key;
							})
						else
							local Success, Message = pcall(function()
								SaveData = Locker.ExportSaveDataCopy(Locker, Locker.Context)
							end)
							if not Success then
								ExportSuccess = false
								LockerLogUserError(Locker, "Locker.ExportSaveDataCopy callback for DataStore {DataStore} key {Key} threw error: {Message}", {
									Traceback = debug.traceback();
									DataStore = Locker.DataStore;
									Key = Locker.Key;
									Message = Message;
								})
							end
						end
					end
					-- If export function threw an error we just have to give up this
					-- frame and try again next frame. It's a bit spammy but this is
					-- really the most robust solution.
					if not ExportSuccess then
						break
					-- Otherwise, we are clear to start the request.
					else
						local ProcessedCommands = {}
						if CanSaveNewData then
							Session.TransformSaveGen = Locker.SaveGen
							Locker.SaveGen += 1
							ProcessedCommands = table.clone(Session.ProcessedCommands)
						end

						local IsReleasing =
							(Locker.State == "state_acquiring_rejected") or
							(next(Locker.InUse) == nil)

						local TransformContext = {}
						Session.TransformContext = TransformContext

						local function TransformFunction(Header: Header?, KeyInfo: DataStoreKeyInfo)
							table.clear(TransformContext)

							local LocalSessionLock = assert(Session.Header.SessionLock, "Local session Header.SessionLock is missing")
							local Cancel = false
							if (type(Header) ~= "table") or
								(type(Header.SessionLock) ~= "table") or
								(not SessionLockEqual(Header.SessionLock, LocalSessionLock))
							then
								TransformContext.Outcome = "session_lost"
								Cancel = true

							elseif not CanSaveNewData then
								Header.WriteCount =
									(if type(Header.WriteCount) == "number" then Header.WriteCount else 0) + 1
								Header.SessionLock = nil
								TransformContext.Outcome = "session_released"

							else
								local NewCommands = {}
								local ForgetCommands = {}
								local UnvisitedProcessedCommands = table.clone(ProcessedCommands)
								if Header.Commands then
									for _, Command in Header.Commands do
										if UnvisitedProcessedCommands[Command._Id] then
											UnvisitedProcessedCommands[Command._Id] = nil
											ForgetCommands[Command._Id] = true
										else
											NewCommands[#NewCommands+1] = Command
										end
									end
									for Id, Command in UnvisitedProcessedCommands do
										ForgetCommands[Command._Id] = true
									end
								end
								Header = {
									SessionLockerVersion = 1;
									SessionLock = nil; -- Set below.
									SessionCount =
										(if type(Header.SessionCount) == "table" then Header.SessionCount else nil) or
										Session.Header.SessionCount;
									WriteCount =
										(if type(Header.WriteCount) == "table" then Header.WriteCount else nil) or
										Session.Header.WriteCount;
									Commands = if NewCommands[1] then NewCommands else nil;
									Data = SaveData;
								}
								assert(Header)
								TransformContext.ForgetCommands = ForgetCommands
								if IsReleasing then
									TransformContext.Outcome = "session_released"
									TransformContext.Header = Header
								else
									Header.SessionLock = SessionLockCreate()
									TransformContext.Outcome = "saved"
									TransformContext.Header = Header
								end
							end

							return
								if Cancel then nil else Header,
								if Cancel then nil else Locker.AssociatedUserIds
						end
						if Locker.UpdateAsync then
							local LocalSessionLock = assert(Session.Header.SessionLock, "Local session Header.SessionLock is missing")
							AsyncPcallSpawn(Session,
								Locker.UpdateAsync,
								Locker,
								Locker.Context,
								TransformFunction,
								LocalSessionLock.UpdatedAt + Locker.SessionExpiry)
						else
							AsyncPcallSpawn(Session,
								Locker.DataStore.UpdateAsync,
								Locker.DataStore,
								Locker.Key,
								TransformFunction)
						end
					end
				end
			end
		end
	end

	return Locker.State == "state_idling"
end

-- MARK: CommandSender
local CommandSenderMeta: CommandSender =
	(function() local C = {}; C.__index = C; return C; end)() :: any
function SessionLocker.CommandSenderNew(): CommandSender
	local CS = {} :: CommandSender
	CS.RequestRetryCooldownMax = 10
	CS.RequestRetryCooldownMin = 1
	CS.CreateHeaderIfMissing = false
	CS.SendIdAccumulator = 0
	CS.Job_ByKey_ByDataStore = {}
	setmetatable(CS :: any, CommandSenderMeta :: any)
	return CS
end
function CommandSenderMeta.ServerShutdownOk(CS: CommandSender): boolean
	return not next(CS.Job_ByKey_ByDataStore)
end
function CommandSenderMeta.QueueSend(
	CS: CommandSender,
	DataStore: DataStore,
	Key: string,
	Commands: {Command}
): number
	CS.SendIdAccumulator += 1
	local SendId = CS.SendIdAccumulator

	local Job_ByKey = CS.Job_ByKey_ByDataStore[DataStore] or {}
	CS.Job_ByKey_ByDataStore[DataStore] = Job_ByKey

	if not Job_ByKey[Key] then
		Job_ByKey[Key] = {
			DataStore = DataStore;
			Key = Key;
			AttemptCount = 0;
			NextAttemptAt = -math.huge;
			Commands = {};
			SendIds = {};
			SentConnections = {};
		}
	end
	local Job = Job_ByKey[Key]
	table.move(Commands, 1, #Commands, #Job.Commands+1, Job.Commands)
	Job.SendIds[#Job.SendIds+1] = SendId
	return SendId
end
-- MARK: > CS Waiting
local SentConnectionMeta: SentConnection =
	(function() local C = {}; C.__index = C; return C; end)() :: any
function SentConnectionMeta.Disconnect(Connection: SentConnection)
	if Connection.Connected then
		Connection.Connected = false
		local Index = table.find(Connection.Job.SentConnections, Connection)
		if Index then
			table.remove(Connection.Job.SentConnections, Index)
		end
	end
end
SentConnectionMeta.Destroy = SentConnectionMeta.Disconnect
function CommandSenderMeta.WhenSent(
	CS: CommandSender,
	SendId: number,
	Callback: (thread|(Sent: boolean, Connection: SentConnection)->())?
): SentConnection
	local Connection = {} :: SentConnection
	Connection.SendId = SendId
	Connection.Callback = Callback
	setmetatable(Connection :: any, SentConnectionMeta :: any)
	if CS.SendIdAccumulator < SendId then
		LogService:Warn("CommandSender:WhenSent() - Cannot wait for a SendId that hasn't been created yet!", {
			Traceback = debug.traceback();
		})
		Connection.Connected = false
		Connection.Done = true
		Connection.Success = false
		if Connection.Callback then
			task.defer(Connection.Callback, Connection.Success, Connection)
		end
	else
		local Job
		-- Do a stupid search for the job lol.
		for _, Job_ByKey in CS.Job_ByKey_ByDataStore do
			for _, ThisJob in Job_ByKey do
				if table.find(ThisJob.SendIds, SendId) then
					Job = ThisJob
					break
				end
			end
		end
		if not Job then
			-- We didn't find a job, that must mean the command has already been
			-- sent.
			Connection.Connected = false
			Connection.Done = true
			Connection.Success = true
			if Connection.Callback then
				task.defer(Connection.Callback, Connection.Success, Connection)
			end
		else
			Connection.Connected = true
			Connection.Done = false
			Connection.Success = false
			Connection.Job = Job
			table.insert(Job.SentConnections, Connection)
		end
	end
	return Connection
end
function CommandSenderMeta.YieldUntilSent(CS: CommandSender, SendId: number): boolean
	local Sent
	if CS.SendIdAccumulator < SendId then
		LogService:Warn("CommandSender:YieldUntilSent() - Cannot wait for a SendId that hasn't been created yet!", {
			Traceback = debug.traceback();
		})
		Sent = false
	else
		local Job
		-- Do a stupid search for the job lol.
		for _, Job_ByKey in CS.Job_ByKey_ByDataStore do
			for _, ThisJob in Job_ByKey do
				if table.find(ThisJob.SendIds, SendId) then
					Job = ThisJob
					break
				end
			end
		end
		if not Job then
			-- We didn't find a job, that must mean the command has already been
			-- sent.
			Sent = true
		else
			local Connection = {} :: SentConnection
			Connection.SendId = SendId
			Connection.Callback = coroutine.running()
			setmetatable(Connection :: any, SentConnectionMeta :: any)
			Connection.Connected = true
			Connection.Done = false
			Connection.Success = false
			Connection.Job = Job
			table.insert(Job.SentConnections, Connection)
			Sent = coroutine.yield()
		end
	end
	return Sent
end
-- MARK: > CS Update
local RNG = Random.new()
function CommandSenderMeta.Update(CS: CommandSender, TimeNow: number): boolean
	for DataStore, Job_ByKey in CS.Job_ByKey_ByDataStore :: {[DataStore]: {[string]: CommandSendJob}} do
		for Key, Job in Job_ByKey do
			while true do
				if Job.Thread then
					break
				
				elseif Job.Result then
					local Result = Job.Result
					local TransformContext = assert(Job.TransformContext)
					Job.Result = nil
					Job.TransformContext = nil

					if (not Result.Success) or
						(not TransformContext.Outcome)
					then
						Job.NextAttemptAt = TimeNow + math.min(
							CS.RequestRetryCooldownMax,
							CS.RequestRetryCooldownMin*(2^Job.AttemptCount))
						Job.AttemptCount += 1
						if not Result.Success then
							local Message = "Request failed for DataStore {DataStore} key {Key} with error: {Message}"
							local MessageContext = {
								DataStore = DataStore;
								Key = Key;
								Message = Message;
							}
							if CS.LogDataStoreError then
								CS.LogDataStoreError(CS, Job, Message, MessageContext)
							else
								LogService:Warn("[CommandSender] "..Message, MessageContext)
							end
						end
					else
						assert(TransformContext.Commands)
						assert(TransformContext.SendIds)

						-- Clear out all commands that have been sent.
						for CommandIndex = #TransformContext.Commands, 1, -1 do
							local Command = TransformContext.Commands[CommandIndex]
							local ArrayIndex = table.find(Job.Commands, Command)
							if ArrayIndex then
								table.remove(Job.Commands, ArrayIndex)
							end
						end
						for SendIndex = #TransformContext.SendIds, 1, -1 do
							local SendId = TransformContext.SendIds[SendIndex]
							local ArrayIndex = table.find(Job.SendIds, SendId)
							if ArrayIndex then
								table.remove(Job.SendIds, ArrayIndex)
							end
						end

						-- Execute sent connections.
						local Sent = TransformContext.Outcome == "success"
						local Index = 1
						while true do
							local Connection = Job.SentConnections[Index]
							if not Connection then
								break
							elseif not table.find(TransformContext.SendIds, Connection.SendId) then
								Index += 1
							else
								table.remove(Job.SentConnections, Index)
								Connection.Connected = false
								Connection.Done = true
								Connection.Success = Sent
								if Connection.Callback then
									task.defer(Connection.Callback, Sent, Connection)
								end
							end
						end
					end
				
				elseif not Job.Commands[1] then
					assert(not Job.SendIds[1])
					Job_ByKey[Job.Key] = nil
					break

				elseif Job.NextAttemptAt > TimeNow then
					break

				else
					-- Begin the job.
					
					local TransformContext = {}
					Job.TransformContext = TransformContext

					local function TransformFunction(Header: Header?, KeyInfo: DataStoreKeyInfo)
						table.clear(TransformContext)
						TransformContext.Commands = table.clone(Job.Commands)
						TransformContext.SendIds = table.clone(Job.SendIds)
						local Cancel = false
						if (not Header) and (CS.CreateHeaderIfMissing) then
							Header = {
								SessionLockerVersion = 1;
								SessionLock = nil;
								SessionCount = 0;
								WriteCount = 0;
								Commands = {};
								Data = nil;
							}
						end
						if (type(Header) ~= "table") or
							(type(Header.SessionLockerVersion) ~= "number") or
							(type(Header.Commands) ~= "table")
						then
							TransformContext.Outcome = "invalid_format"
							Cancel = true
						else
							TransformContext.Outcome = "success"
							local Added = false
							for _, Command in TransformContext.Commands do
								while true do
									if not Command._Id then
										const Dictionary = {
											"1", "2", "3", "4", "5", "6", "7", "8", "9", "0",
											"A", "B", "C", "D", "E", "F", "G", "H", "I", "J",
											"K", "L", "M", "N", "O", "P", "Q", "R", "S", "T",
											"U", "V", "W", "X", "Y", "Z"
										}
										table.freeze(Dictionary)
										-- 36^4 = 1.6M possibilities. So collisions are unlikely.
										local Count = 4
										local Chars = table.create(Count)
										for Index = 1, Count do
											Chars[#Chars+1] = Dictionary[RNG:NextInteger(1, #Dictionary)]
										end
										Command._Id = table.concat(Chars)
									else
										-- But we still try to avoid collisions, even
										-- though they're pretty rare. In a large game
										-- that may have millions of players at once,
										-- collisions may actually be pretty frequent.
										local FoundDuplicate = false
										for _, ThisCommand in Header.Commands do
											if ThisCommand._Id == Command._Id then
												FoundDuplicate = true
												break
											end
										end
										if FoundDuplicate then
											-- Try again, generate a new ID.
											Command._Id = nil :: any
										else
											Header.Commands[#Header.Commands+1] = Command
											Added = true
											break
										end
									end
								end
							end
							if not Added then
								Cancel = true
							end
						end

						-- We don't assign UserIds here, we just reuse the existing
						-- UserIds. This means users who have commands created without
						-- ever having had any save data beforehand won't be cleared
						-- automatically for GDPR compliance I guess, but since it's
						-- just commands, the information stored here is minimal
						-- anyway. Once an actual session is started for that user,
						-- they will be assigned a UserId. So it's fine.... probably.
						return
							if not Cancel then Header else nil,
							if not Cancel then KeyInfo:GetUserIds() else nil
					end
					if CS.UpdateAsync then
						AsyncPcallSpawn(Job,
							CS.UpdateAsync,
							CS,
							Job,
							TransformFunction)
					else
						AsyncPcallSpawn(Job,
							Job.DataStore.UpdateAsync,
							Job.DataStore,
							Job.Key,
							TransformFunction)
					end
				end
			end
		end
		if not next(Job_ByKey) then
			CS.Job_ByKey_ByDataStore[DataStore] = nil
		end
	end
	return not next(CS.Job_ByKey_ByDataStore)
end

-- MARK: MigrationSteward
local MigrationStewardMeta: MigrationSteward =
	(function() local C = {}; C.__index = C; return C; end)() :: any
function SessionLocker.MigrationStewardNew()
	local MS = {} :: MigrationSteward
	MS.Migrators = {}
	MS.Regressors = {}
	setmetatable(MS :: any, MigrationStewardMeta :: any)
	return MS
end
function MigrationStewardMeta.AddMigratorFor(MS: MigrationSteward, Version: number, Migrator: Migrator)
	if MS.Migrators[Version] then
		error(("MigrationSteward:AddMigratorFor() - Migrator for version %s already exists!"):format(tostring(Version)))
	end
	MS.Migrators[Version] = Migrator
end
function MigrationStewardMeta.AddRegressorFor(MS: MigrationSteward, Version: number, Regressor: Migrator)
	if MS.Regressors[Version] then
		error(("MigrationSteward:AddRegressorFor() - Regressor for version %s already exists!"):format(tostring(Version)))
	end
	MS.Regressors[Version] = Regressor
end
function MigrationStewardMeta.ValidateExist(MS: MigrationSteward, MigratorVersion: number?, RegressorVersion: number?): boolean
	local Success = true
	if MigratorVersion and not MS.Migrators[MigratorVersion] then
		warn(("MigrationSteward:ValidateExist() - Migrator for version %s does not exist!"):format(tostring(MigratorVersion)))
		Success = false
	end
	if RegressorVersion and not MS.Regressors[RegressorVersion] then
		warn(("MigrationSteward:ValidateExist() - Regressor for version %s does not exist!"):format(tostring(RegressorVersion)))
		Success = false
	end
	return Success
end
function MigrationStewardMeta:CanMigrate(MS: MigrationSteward, SaveData: any)
	if type(SaveData) ~= "table" then
		return false
	else
		local Version =
			if (type(SaveData.Version) ~= "table") or
				(type(SaveData.Version[1]) ~= "number")
			then 0 else SaveData.Version[1]
		return MS.Migrators[Version] ~= nil
	end
end
function MigrationStewardMeta:CanRegress(MS: MigrationSteward, SaveData: any)
	if type(SaveData) ~= "table" then
		return false
	else
		return true
	end
end
-- MARK: > TryMigrate
function MigrationStewardMeta.TryMigrate(MS: MigrationSteward, SaveData: any, LogInfo: any)
	local ResultSaveData = nil
	if type(SaveData) == "table" then
		if (type(SaveData.Version) ~= "table") or
			(type(SaveData.Version[1]) ~= "number")
		then
			SaveData.Version = {0}
			LogService:Warn("MigrationSteward:TryMigrate() - {Info} - Got data with invalid version, resetting to Version 0.", {
				Traceback = debug.traceback();
				Info = LogInfo;
			})
		end
		local LastMigrator
		while true do
			local Version = SaveData.Version[1]
			local Migrator = MS.Migrators[Version]
			-- Warn that no migrator is defined.
			if not Migrator then
				LogService:Warn("MigrationSteward:TryMigrate() - {Info} - Migrator for version {Version} is not defined.", {
					Traceback = debug.traceback();
					Info = LogInfo;
					Version = Version;
				})
				break

			-- We are done if we visit the same migrator twice.
			elseif Migrator == LastMigrator then
				ResultSaveData = SaveData
				break

			-- Otherwise we run the migration.
			else
				LastMigrator = Migrator
				local MigratedData
				local Success, Message = pcall(function()
					MigratedData = Migrator(SaveData)
				end)
				if not Success then
					LogService:Warn("MigrationSteward:TryMigrate() - {Info} - Migrator for version {Version} failed with error: {Message}", {
						Traceback = debug.traceback();
						Info = LogInfo;
						Version = Version;
						Message = Message;
					})
					break
				elseif not MigratedData then
					LogService:Warn("MigrationSteward:TryMigrate() - {Info} - Migrator for version {Version} failed without an error.", {
						Traceback = debug.traceback();
						Info = LogInfo;
						Version = Version;
					})
					break
				elseif
					(type(MigratedData.Version) ~= "table") or
					(type(MigratedData.Version[1]) ~= "number")
				then
					LogService:Warn("MigrationSteward:TryMigrate() - {Info} - Migrator for version {VersionInput} produced invalid version {VersionOutput}", {
						Traceback = debug.traceback();
						Info = LogInfo;
						VersionInput = Version;
						VersionOutput = MigratedData.Version;
					})
					break
				else
					-- Migrator succeeded, let's continue.
					SaveData = MigratedData
				end
			end
		end
	end
	return ResultSaveData
end
-- MARK: > TryRegress
function MigrationStewardMeta.TryRegress(MS: MigrationSteward, SaveData: any, LogInfo: any)
	local ResultSaveData = nil
	if type(SaveData) == "table" then
		if (type(SaveData.Version) ~= "table") or
			(type(SaveData.Version[1]) ~= "number")
		then
			SaveData.Version = {0}
			LogService:Warn("MigrationSteward:TryRegress() - {Info} - Got data with invalid version, resetting to Version 0.", {
				Traceback = debug.traceback();
				Info = LogInfo;
			})
		end

		local LastRegressor
		local Fail = false
		while true do
			local Version = SaveData.Version[1]
			local Regressor = MS.Regressors[Version]

			-- If we don't have a regressor that's fine, we are done.
			if not Regressor then
				break

			-- We are done if we visit the same regressor twice.
			elseif Regressor == LastRegressor then
				break

			-- Otherwise we run the regression.
			else
				LastRegressor = Regressor
				local RegressedData
				local Success, Message = pcall(function()
					RegressedData = Regressor(SaveData)
				end)
				if not Success then
					Fail = true
					LogService:Warn("MigrationSteward:TryRegress() - {Info} - Regressor for version {Version} failed with error: {Message}", {
						Traceback = debug.traceback();
						Info = LogInfo;
						Version = Version;
						Message = Message;
					})
					break
				elseif not RegressedData then
					Fail = true
					LogService:Warn("MigrationSteward:TryRegress() - {Info} - Regressor for version {Version} failed without an error.", {
						Traceback = debug.traceback();
						Info = LogInfo;
						Version = Version;
					})
					break
				elseif
					(type(RegressedData.Version) ~= "table") or
					(type(RegressedData.Version[1]) ~= "number")
				then
					Fail = true
					LogService:Warn("MigrationSteward:TryRegress() - {Info} - Regressor for version {VersionInput} produced invalid version {VersionOutput}", {
						Traceback = debug.traceback();
						Info = LogInfo;
						VersionInput = Version;
						VersionOutput = RegressedData.Version;
					})
					break
				else
					-- Regressor succeeded, let's continue.
					SaveData = RegressedData
				end
			end
		end

		-- Do nothing if we failed.
		if Fail then
			-- (nothing)

		-- Check whether we ended on a valid version.
		elseif not MS.Migrators[SaveData.Version[1]] then
			LogService:Warn("MigrationSteward:TryRegress() - {Info} - Regressors ended on version {Version} which does not have a Migrator!", {
				Traceback = debug.traceback();
				Info = LogInfo;
				Version = SaveData.Version[1];
			})

		-- Store save data if we succeeded.
		else
			ResultSaveData = SaveData
		end
	end
	return ResultSaveData
end

-- MARK: ProductProcessor
local function PPLogUserError(PP: ProductProcessor, Message: string, MessageContext: {[string]: any})
	if PP.LogUserError then
		PP.LogUserError(PP, Message, MessageContext)
	else
		LogService:Warn("[SessionLocker] "..Message, MessageContext)
	end
end
local ProductProcessorMeta: ProductProcessor =
	(function() local C = {}; C.__index = C; return C; end)() :: any
function SessionLocker.ProductProcessorNew(): ProductProcessor
	local PP = {} :: ProductProcessor
	PP.Jobs = {}
	setmetatable(PP :: any, ProductProcessorMeta :: any)
	return PP
end
function ProductProcessorMeta.ServerShutdownOk(PP: ProductProcessor): boolean
	return not next(PP.Jobs)
end
function ProductProcessorMeta.Validate(
	PP: ProductProcessor,
	UserData: any,
	ReceiptInfo: ReceiptInfo,
	Locker: LockerAny
): boolean
	local Verdict = PP.Process("validate", UserData, ReceiptInfo, Locker)
	return
		(Verdict == true) or
		(Verdict == "applied") or
		(Verdict == "applied_saving_is_unnecessary")
end

-- MARK: > PP Waiting
local ProcessedConnectionMeta: ProcessedConnection =
	(function() local C = {}; C.__index = C; return C; end)() :: any
function ProcessedConnectionMeta.Disconnect(Connection: ProcessedConnection)
	if Connection.Connected then
		Connection.Connected = false
		Connection.Job.ProcessedConnection = nil
	end
end
ProcessedConnectionMeta.Destroy = ProcessedConnectionMeta.Disconnect
function ProductProcessorMeta.WhenProcessed(
	PP: ProductProcessor,
	UserData: any,
	ReceiptInfo: ReceiptInfo,
	Locker: LockerAny,
	Callback: (thread|(boolean, ProcessedConnection)->())?
): ProcessedConnection
	local Job = {} :: ProductProcessorJob
	PP.Jobs[#PP.Jobs+1] = Job
	Job.UserData = UserData
	Job.ReceiptInfo = ReceiptInfo
	Job.Locker = Locker
	Job.SavedConnections = {}
	local Connection = {} :: ProcessedConnection
	Connection.ProductProcessor = PP
	Connection.Job = Job
	Job.ProcessedConnection = Connection
	Connection.Callback = Callback
	Connection.Connected = true
	Connection.Done = false
	Connection.Success = false
	setmetatable(Connection :: any, ProcessedConnectionMeta :: any)
	return Connection
end
function ProductProcessorMeta.YieldUntilProcessed(
	PP: ProductProcessor,
	UserData: any,
	ReceiptInfo: ReceiptInfo,
	Locker: LockerAny
)
	local Job = {} :: ProductProcessorJob
	PP.Jobs[#PP.Jobs+1] = Job
	Job.UserData = UserData
	Job.ReceiptInfo = ReceiptInfo
	Job.Locker = Locker
	Job.SavedConnections = {}
	local Connection = {} :: ProcessedConnection
	Connection.ProductProcessor = PP
	Connection.Job = Job
	Job.ProcessedConnection = Connection
	Connection.Callback = coroutine.running()
	Connection.Connected = true
	Connection.Done = false
	Connection.Success = false
	setmetatable(Connection :: any, ProcessedConnectionMeta :: any)
	local Success = coroutine.yield()
	return Success
end

-- MARK: > PP Update
function ProductProcessorMeta.Update(PP: ProductProcessor, TimeNow: number)
	local JobIndex = 1
	while true do
		local Job = PP.Jobs[JobIndex]
		if not Job then
			break
		else
			local Locker = Job.Locker
			local JobSuccess = false
			local Done = false
			while true do
				-- If we have ongoing saved connections, we need to wait for those
				-- to finish.
				if Job.SavedConnections then
					local Connections = Job.Connections
					local Failed = false
					for Index = #Connections, 1, -1 do
						local Connection = Connections[Index]
						-- Waiting for the save to complete.
						if Connection.Connected then
							break
						-- Save succeeded, we no longer need to track this one.
						elseif Connection.Success then
							table.remove(Connections, Index)
						-- Save failed for one of the lockers involved, abort
						-- everything.
						else
							Failed = true
							break
						end
					end
					-- Wait for saves to complete.
					if Connections[1] then
						break
					else
						Job.Locker:MarkShouldRelease(Job)
						Job.SavedConnections = nil
						if Failed then
							for _, Connection in Connections do
								Connection:Disconnect()
							end
							table.clear(Connections)
						else
							if PP.Process then
								local Success, Message = pcall(function()
									PP.Process("saved", Job.UserData, Job.ReceiptInfo, Job.Locker)
								end)
								if not Success then
									PPLogUserError(PP, "ProductProcessor.Process() callback for Op {Op} ProductId {ProductId} and Locker DataStore {DataStore} Key {Key} threw error: {Message}", {
										Traceback = debug.traceback();
										Message = Message;
										Op = Job.ProductOp;
										ProductId = if type(Job.ReceiptInfo) == "table" then Job.ReceiptInfo.ProductId else nil;
										DataStore = Locker.DataStore;
										Key = Locker.Key;
									})
								end
							end
							JobSuccess = true
							Done = true
							break
						end
					end
				-- Once the Locker is no longer usable, we have to quit trying to
				-- process products and just cancel the jobs instead. We shouldn't
				-- rely on Locker being deleted since the user is not required to do
				-- so. So, we just have to cancel payment processing when the locker
				-- goes idle also. It's fine to do this since it means the user has
				-- fully stopped using the data in their game systems anyway.
				elseif Locker.IsDeleted or Locker.IsIdling then
					JobSuccess = false
					Done = true
					break
				-- If we are not ready to start processing product purchases yet
				-- then we just have to wait.
				elseif
					((not PP.CanSaveProducts) and (not Locker.IsAvailable)) or
					((PP.CanSaveProducts) and (not PP.CanSaveProducts(Locker)))
				then
					break
				else
					local InvolvedLockers = {Locker}
					-- If we are missing a Process function, then we just log a
					-- warning and cancel the job.
					if not PP.Process then
						PPLogUserError(PP, "ProductProcessor.Process() callback has not been defined, so a product could not be processed.", {
							Traceback = debug.traceback();
						})
						JobSuccess = false
						Done = true
						break
					else
						-- Then we actually apply the product.
						local Verdict, ExtraLocker
						local Success, Message = pcall(function()
							Verdict, ExtraLocker = PP.Process(
								"apply", Job.UserData, Job.ReceiptInfo, Locker)
						end)
						if not Success then
							PPLogUserError(PP, "ProductProcessor.Process() callback for Op {Op} ProductId {ProductId} and Locker DataStore {DataStore} Key {Key} threw error: {Message}", {
								Traceback = debug.traceback();
								Message = Message;
								Op = "apply";
								ProductId = if type(Job.ReceiptInfo) == "table" then Job.ReceiptInfo.ProductId else nil;
								DataStore = Locker.DataStore;
								Key = Locker.Key;
							})
							Verdict = "cancelled"
						elseif Verdict == "applied_saving_is_unnecessary" then
							JobSuccess = false
							Done = true
							break
						else
							local Valid
							if (Verdict == "cancelled") or
								(Verdict == false) or
								(Verdict == nil)
							then
								Valid = false
							elseif
								(Verdict ~= "applied") and
								(Verdict ~= true)
							then
								Valid = false
								PPLogUserError(PP, "ProductProcessor.Process() callback for Op {Op} ProductId {ProductId} and Locker DataStore {DataStore} Key {Key} returned invalid Verdict {Verdict}", {
									Traceback = debug.traceback();
									Op = Job.ProductOp;
									ProductId = if type(Job.ReceiptInfo) == "table" then Job.ReceiptInfo.ProductId else nil;
									DataStore = Locker.DataStore;
									Key = Locker.Key;
									Verdict = Verdict;
								})
							elseif not ExtraLocker then
								Valid = true
							elseif
								((not PP.CanSaveProducts) and (not ExtraLocker.IsAvailable)) or
								((PP.CanSaveProducts) and (not PP.CanSaveProducts(ExtraLocker)))
							then
								Valid = false
								PPLogUserError(PP, "ProductProcessor.Process() callback for Op {Op} ProductId {ProductId} and Locker DataStore {DataStore} Key {Key} returned ExtraLocker that was not in a savable state!", {
									Traceback = debug.traceback();
									Op = Job.ProductOp;
									ProductId = if type(Job.ReceiptInfo) == "table" then Job.ReceiptInfo.ProductId else nil;
									DataStore = Locker.DataStore;
									Key = Locker.Key;
								})
							else
								Valid = true
								InvolvedLockers[#InvolvedLockers+1] = ExtraLocker
							end
							if not Valid then
								JobSuccess = false
								Done = true
								break
							else
								-- Now we have to wait for data to save for all Lockers
								-- involved in the purchase.
								local Connections = {}
								Job.SavedConnections = Connections
								for _, ThisLocker in InvolvedLockers do
									ThisLocker:MarkShouldSaveNow()
									Connections[#Connections+1] = ThisLocker:WhenSaved()
								end

								-- If other Lockers are involved in this product's
								-- processing, we make sure to the keep purchaser's Locker
								-- alive until the others have finished processing.
								if InvolvedLockers[2] then
									Locker:MarkShouldAcquire(Connections)
								end
							end
						end
					end
				end
			end
			if not Done then
				JobIndex += 1
			else
				table.remove(PP.Jobs, JobIndex)

				local Connection = Job.ProcessedConnection
				if Connection then
					Job.ProcessedConnection = nil
					Connection.Done = true
					Connection.Success = JobSuccess
					Connection.Connected = false
					if Connection.Callback then
						task.defer(Connection.Callback, Connection.Success)
					end
				end
			end
		end
	end
	return not next(PP.Jobs)
end

--
-- MARK: Example code
--
--[==[

-- Define save data format & migrators
local MigrationSteward = SessionLocker.MigrationStewardNew()

type SaveDataV1 = {
	Version: {number};
	PurchaseHistory: {string};
	ProductCredit: {[number]: number};

	Coins: number;
}
MigrationSteward:AddMigratorFor(1, function(Data)
	local DataV2 = Data :: SaveDataV2
	DataV2.Version = {2}
	DataV2.Diamonds = 0
	return true
end)

type SaveDataV2 = {
	Version: {number};
	PurchaseHistory: {string};
	ProductCredit: {[number]: number};

	Coins: number;
	Diamonds: number;
}
MigrationSteward:AddMigratorFor(2, function(Data)
	return true
end)

local DefaultSaveData: SaveDataV2 = {
	Version = {2};
	PurchaseHistory = {};
	ProductCredit = {};

	Coins = 0;
	Diamonds = 0; -- Added in version 2.
}
MigrationSteward:Validate(DefaultSaveData.Version)

-- Define types.
type LockerContext = {
	UserId: number;
	PlayerStates: {PlayerState};
	SaveDataSource: "offline" | "readonly" | "session";
	SaveDataCanSave: boolean;
	SaveData: SaveData;
}
type LockerMine = SessionLocker.Locker<LockerContext>
type PlayerState = {
	Player: Player;
	Locker: LockerMine;
}

-- Define server state (as a sealed table)
local State = (function() return {

	PlayerState_ByPlayer = {} :: {[Player]: PlayerState};
	Locker_ByUserId = {} :: {[number]: Lock};
	CommandSender = SessionLocker.CommandSenderNew();
	ProductProcessor = SessionLocker.ProductProcessorNew();

} end)();

-- Define template for locker.
local LockerTemplate = SessionLocker.LockerNew() :: LockerMine
LockerTemplate.DataStore = DataStoreService:GetDataStore("SaveData")
function LockerTemplate.ExportSaveDataCopy(Locker, Context)
	local Copy = TableDeepCopy(Context.SaveData)
	if not MigrationSteward:TryRegress(Copy) then
		LogService:Error("Failed to regress save data, starting from version {VersionMajor}", {
			VersionMajor = Context.Version[1];
			Version = Context.Version;
		})
	end
	return Copy
end
function LockerTemplate.ImportSaveData(Locker, Context, SaveData)
	if not MigrationSteward:TryMigrate(SaveData) then
		return nil
	else
		return SaveData
	end
end
function LockerTemplate.TransformSaveData(Locker, Context, SaveData)
	local CanAcquireLock = MigrationSteward:CanMigrate(SaveData)
	return CanAcquireLock, SaveData
end
function LockerTemplate.WatchLifecycle(Locker: LockerMine, Context, Event, SaveData)
	if Event == "unmounted" then
		-- @ApplyDelta Here, we could also theoretically get a delta from the last
		-- saved data table (not officially implemented as an API yet tho), and
		-- then apply that delta to the offline save data. So unsaved changes
		-- persist... but, eh.
		if Context.SaveDataSource ~= "offline" then
			Context.SaveDataSource = "offline"
			Context.SaveDataCanSave = false
			Context.SaveData = TableDeepCopy(DefaultSaveData)
		end
	
	elseif Event == "mounted" then
		-- Merge offline save data into the new online save data.
		if Context.SaveDataSource == "offline" then
			SaveData.Coins += Context.SaveData.Coins
			SaveData.Diamonds += Context.SaveData.Diamonds
		end
		Context.SaveDataSource = if Locker.IsReadOnly then "readonly" else "session"
		Context.SaveDataCanSave = not Locker.IsReadOnly
		Context.SaveData = SaveData

	elseif Event == "state_deleted" then
		-- This is just optional verification.
		if Context.PlayerStates[1] then
			LogService:Warn("Locker {UserId} was deleted while it still had PlayerState(s).", {
				Traceback = debug.traceback();
				UserId = Context.UserId;
				PlayerStatesCount = #Context.PlayerStates;
			})
		end
		table.clear(Context.PlayerStates)
	end
end

-- Manage player lifetimes.
local function PlayerRemoving(Player)
	local PlayerState = State.PlayerState_ByPlayer[Player]
	if PlayerState then
		PlayerState.Locker:MarkShouldRelease(PlayerState)
		local Array = PlayerState.Locker.Context.PlayerStates
		local Index = table.find(Array, PlayerState)
		if Index then
			table.remove(Array, Index)
		end
	end
end
local Players = game:GetService("Players")
Players.PlayerRemoving:Connect(PlayerRemoving)
local function PlayerAdded(Player)
	local PlayerState = {}
	State.PlayerState_ByPlayer[Player] = PlayerState
	PlayerState.Player = Player
	-- We can reuse a Locker if it already exists.
	if State.Locker_ByUserId[Player.UserId] then
		PlayerState.Locker = State.Locker_ByUserId[Player.UserId]
		table.insert(Locker.Context.PlayerStates, PlayerState)
	else
		local Locker = LockerTemplate:Derive()
		State.Locker_ByUserId[Player.UserId] = Locker
		Locker.Key = tostring(Player.UserId)
		Locker.AssociatedUserIds = {Player.UserId}
		Locker.Context = {
			UserId = Player.UserId;
			PlayerStates = {PlayerState};
			SaveDataWasOnline = false;
			SaveDataCanSave = false;
			SaveData = TableDeepCopy(DefaultSaveData);
		}
		Locker:Init()
		PlayerState.Locker = Locker
	end
	PlayerState.Locker:MarkShouldAcquire(PlayerState)
end
Players.PlayerAdded:Connect(PlayerAdded)
for _, Player in Players:GetPlayers() do
	task.spawn(PlayerAdded, Player)
end

-- Prevent server from shutting down while things are still happening.
game:BindToClose(function()
	while
		(next(State.Locker_ByUserId) ~= nil) or
		(not State.CommandSender:ServerShutdownOk()) or
		(not State.ProductProcessor:ServerShutdownOk())
	do
		task.wait()
	end
end)
-- Update state machines!
RunService.Heartbeat:Connect(function()
	local TimeNow = tick()
	for UserId, Locker in State.Locker_ByUserId do
		if Locker:Update(TimeNow) then
			State.Locker_ByUserId[UserId] = nil
			Locker:MarkDeleted()
		end
	end
	State.CommandSender:Update(TimeNow)
	State.ProductProcessor:Update()
end)

-- Safe handling of product purchases.
function State.ProductProcessor.CanSaveProducts(Locker)
	return Locker.IsAvailable and Locker.Context.SvaeDataCanSave
end
function State.ProductProcessor.Process(Op, UserData, ReceiptInfo, Locker)
	-- product: buy +100 coins for yourself
	if ReceiptInfo.ProductId == 111111 then
		if Op == "apply" then
			local AlreadyProcessed = false
			local SaveData = Locker.Context.SaveData
			for _, Entry in SaveData.PurchaseHistory do
				if Entry[2] == ReceiptInfo.PurchaseId then
					AlreadyProcessed = true
					break
				end
			end
			if AlreadyProcessed then
				return "applied_saving_is_unnecessary"
			else
				SaveData.PurchaseHistory[#SaveData.PurchaseHistory+1] = {
					ReceiptInfo.ProductId;
					ReceiptInfo.PurchaseId;
					os.time();
				}
				SaveData.Coins += 100
				return "applied"
			end
		end
	-- product: gift +100 coins to another player
	elseif ReceiptInfo.ProductId == 222222 then
		if Op == "apply" then
			UserData.TargetUserId = UserData.TargetUserId or
				GetRecentGiftTarget(UserData.Player)
			local TargetLocker = State.Locker_ByUserId[UserData.TargetUserId]
			if (not TargetLocker) or
				(not State.ProductProcessor.CanSaveProducts(TargetLocker))
			then
				return "cancelled"
			else
				TargetLocker.Context.SaveData.Coins += 100
				return "applied", TargetLocker
			end
		end
	end
	return "cancelled"
end
MarketplaceService.ProcessReceipt = function(ReceiptInfo)
	local Result = Enum.ProductPurchaseDecision.NotProcessedYet
	local Locker = State.Locker_ByUserId[ReceiptInfo.UserId]
	if Locker and
		State.ProductProcessor.CanSaveProducts(Locker)
	then
		local UserData = {}
		UserData.Player = game.Players:GetPlayerByUserId(ReceiptInfo.UserId)
		if UserData.Player then
			local Success = State.ProductProcessor:YieldUntilProcessed(
				UserData, ReceiptInfo, Locker)
			if Success then
				Result = Enum.ProductPurchaseDecision.PurchaseGranted
			end
		end
	end
	return Result
end
--]==]